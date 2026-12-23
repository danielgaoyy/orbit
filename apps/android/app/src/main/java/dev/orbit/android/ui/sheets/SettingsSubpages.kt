package dev.orbit.android.ui.sheets

import android.Manifest
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.StringRes
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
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
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import dev.orbit.android.BuildConfig
import dev.orbit.android.R
import dev.orbit.android.notifications.OrbitNotificationHelper
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitCliHarnessStatus
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.OrbitTaskRoutingSnapshot
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.exportHostPairingUri
import dev.orbit.android.store.fetchUsageInsights
import dev.orbit.android.store.getTaskRoutingSnapshot
import dev.orbit.android.store.listCliHarnesses
import dev.orbit.android.store.refreshProviderModelsNow
import dev.orbit.android.store.refreshRecommendedTaskRouting
import dev.orbit.android.store.runScopedCoreRpc
import dev.orbit.android.store.updateCliHarnesses
import dev.orbit.android.ui.shell.formatCompactHostCardLabel
import dev.orbit.android.ui.theme.OrbitAppearanceMode
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitGroupedSectionHeader
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import dev.orbit.android.ui.theme.rememberReducedMotionEnabled
import java.util.Locale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.orbit_ffi_uniffi.FfiAcpAgentAvailability
import uniffi.orbit_ffi_uniffi.FfiAcpAgentSource
import uniffi.orbit_ffi_uniffi.FfiAcpAgentSpec
import uniffi.orbit_ffi_uniffi.FfiCloudSyncStatus
import uniffi.orbit_ffi_uniffi.FfiHostCard
import uniffi.orbit_ffi_uniffi.FfiHostDetail
import uniffi.orbit_ffi_uniffi.FfiHostRouteMode
import uniffi.orbit_ffi_uniffi.FfiProviderKind
import uniffi.orbit_ffi_uniffi.FfiProviderModelCatalog
import uniffi.orbit_ffi_uniffi.FfiProviderQuota
import uniffi.orbit_ffi_uniffi.FfiPushPreferences
import uniffi.orbit_ffi_uniffi.FfiReasoningEffort
import uniffi.orbit_ffi_uniffi.FfiSessionMode
import uniffi.orbit_ffi_uniffi.FfiStepDisplayMode
import uniffi.orbit_ffi_uniffi.FfiUsageInsightsSnapshot
import uniffi.orbit_ffi_uniffi.GuardianPolicyConfig
import uniffi.orbit_ffi_uniffi.GuardianRiskLevel
import uniffi.orbit_ffi_uniffi.PermissionRuleDecision
import uniffi.orbit_ffi_uniffi.PermissionRulePatternKind
import uniffi.orbit_ffi_uniffi.PermissionRuleRecord
import uniffi.orbit_ffi_uniffi.PermissionRuleScopeKind
import uniffi.orbit_ffi_uniffi.PermissionRuleSource
import uniffi.orbit_ffi_uniffi.PermissionRuleToolKind
import uniffi.orbit_ffi_uniffi.PushPreferences
import uniffi.orbit_ffi_uniffi.UpdatePushPreferencesRequest
import uniffi.orbit_ffi_uniffi.UpsertPermissionRuleInput
import uniffi.orbit_ffi_uniffi.fallbackProviderCatalog

// ---------------------------------------------------------------------------
// Group 1 · Preferences: General (SOLE home of Default Permission Mode · H-55)
// ---------------------------------------------------------------------------

@Composable
internal fun SettingsGeneralSubpage(
    store: OrbitAndroidStore?,
    liveUi: OrbitUiState?,
    focusKey: String,
    onShowToast: (String) -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = rememberOrbitHaptics()

    val savedDefaultModeFlow by OrbitDefaultPermissionModeFlow.collectAsStateWithLifecycle()
    val savedSendBehaviorFlow by OrbitSendBehaviorSlugFlow.collectAsStateWithLifecycle()
    val savedEnterToSendFlow by OrbitEnterToSendFlow.collectAsStateWithLifecycle()

    var defaultMode by remember {
        mutableStateOf(
            OrbitFormatters.normalizeSessionMode(
                savedDefaultModeFlow
                    ?: if (hasSavedDefaultPermissionMode(context)) {
                        loadSavedDefaultPermissionMode(context)
                    } else {
                        liveUi?.composer?.mode ?: loadSavedDefaultPermissionMode(context)
                    },
            ),
        )
    }
    var sendBehavior by remember {
        mutableStateOf(savedSendBehaviorFlow ?: loadSavedSendBehaviorSlug(context))
    }
    var enterToSend by remember {
        mutableStateOf(savedEnterToSendFlow ?: loadSavedEnterToSend(context))
    }

    LaunchedEffect(savedDefaultModeFlow) {
        savedDefaultModeFlow?.let { defaultMode = OrbitFormatters.normalizeSessionMode(it) }
    }
    LaunchedEffect(savedSendBehaviorFlow) {
        savedSendBehaviorFlow?.let { sendBehavior = normalizeSendBehaviorSlug(it) }
    }
    LaunchedEffect(savedEnterToSendFlow) {
        savedEnterToSendFlow?.let { enterToSend = it }
    }

    val permissionOptions = remember {
        listOf(
            Triple(FfiSessionMode.Default, R.string.w2_settings_mode_default, R.string.w2_settings_mode_default_desc),
            Triple(FfiSessionMode.Auto, R.string.w2_settings_mode_auto, R.string.w2_settings_mode_auto_desc),
            Triple(
                FfiSessionMode.AcceptEdits,
                R.string.w2_settings_mode_accept_edits,
                R.string.w2_settings_mode_accept_edits_desc,
            ),
            Triple(
                FfiSessionMode.FullAccess,
                R.string.w2_settings_mode_full_access,
                R.string.w2_settings_mode_full_access_desc,
            ),
        )
    }

    val sendBehaviorOptions = remember {
        listOf(
            Triple("queue", R.string.w2_settings_send_queue, R.string.w2_settings_send_queue_desc),
            Triple("steer", R.string.w2_settings_send_steer, R.string.w2_settings_send_steer_desc),
        )
    }

    val configuration = LocalConfiguration.current
    val activeLocaleLabel = remember(configuration) {
        val loc = configuration.locales[0] ?: Locale.getDefault()
        loc.getDisplayLanguage(loc).replaceFirstChar { it.uppercase(loc) }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas)
            .imePadding()
            .navigationBarsPadding(),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_item_general),
            onBack = onBack,
        )

        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth(),
            contentAlignment = Alignment.TopCenter,
        ) {
            LazyColumn(
                modifier = Modifier
                    .fillMaxSize()
                    .widthIn(max = 740.dp),
                contentPadding = PaddingValues(
                    start = OrbitSpacing.lg,
                    end = OrbitSpacing.lg,
                    top = OrbitSpacing.xs,
                    bottom = OrbitSpacing.xl,
                ),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.lg),
            ) {
                // 1. Default Permission Mode (SOLE home per H-55)
                item(key = "general_default_mode") {
                    Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                        OrbitGroupedSectionHeader(
                            title = stringResource(R.string.w2_settings_general_default_mode_section),
                            modifier = Modifier.semantics { heading() },
                        )
                        OrbitSettingsHighlightCard(highlighted = focusKey == "default_mode") {
                            OrbitGroupedInsetCard(modifier = Modifier.selectableGroup()) {
                                permissionOptions.forEachIndexed { idx, (mode, titleRes, descRes) ->
                                    OrbitSettingsChoiceRow(
                                        title = stringResource(titleRes),
                                        subtitle = stringResource(descRes),
                                        selected = defaultMode == mode,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            val normalizedMode = OrbitFormatters.normalizeSessionMode(mode)
                                            defaultMode = normalizedMode
                                            if (store != null) {
                                                store.setAccountDefaultPermissionMode(normalizedMode)
                                            } else {
                                                saveDefaultPermissionMode(context, normalizedMode)
                                            }
                                        },
                                    )
                                    if (idx < permissionOptions.lastIndex) {
                                        OrbitSettingsCardDivider()
                                    }
                                }
                            }
                        }
                        Text(
                            text = stringResource(R.string.w2_settings_general_default_mode_hint),
                            style = typography.meta,
                            color = colors.fgTertiary,
                            modifier = Modifier.padding(horizontal = OrbitSpacing.xs),
                        )
                    }
                }

                // 2. Default Send Behavior While Running
                item(key = "general_send_behavior") {
                    Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                        OrbitGroupedSectionHeader(
                            title = stringResource(R.string.w2_settings_general_send_section),
                            modifier = Modifier.semantics { heading() },
                        )
                        OrbitSettingsHighlightCard(highlighted = focusKey == "send_behavior") {
                            OrbitGroupedInsetCard(modifier = Modifier.selectableGroup()) {
                                sendBehaviorOptions.forEachIndexed { idx, (slug, titleRes, descRes) ->
                                    OrbitSettingsChoiceRow(
                                        title = stringResource(titleRes),
                                        subtitle = stringResource(descRes),
                                        selected = sendBehavior == slug,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            val normalizedSlug = normalizeSendBehaviorSlug(slug)
                                            sendBehavior = normalizedSlug
                                            if (store != null) {
                                                store.setActiveTurnSendBehavior(normalizedSlug)
                                            } else {
                                                saveSendBehaviorSlug(context, normalizedSlug)
                                            }
                                        },
                                    )
                                    if (idx < sendBehaviorOptions.lastIndex) {
                                        OrbitSettingsCardDivider()
                                    }
                                }
                                OrbitSettingsCardDivider()
                                OrbitSettingsToggleRow(
                                    title = stringResource(R.string.w2_settings_enter_to_send),
                                    subtitle = stringResource(R.string.w2_settings_enter_to_send_desc),
                                    checked = enterToSend,
                                    onCheckedChange = { next ->
                                        enterToSend = next
                                        saveEnterToSend(context, next)
                                    },
                                )
                            }
                        }
                    }
                }

                // 3. Language
                item(key = "general_language") {
                    Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                        OrbitGroupedSectionHeader(
                            title = stringResource(R.string.w2_settings_general_language_section),
                            modifier = Modifier.semantics { heading() },
                        )
                        OrbitSettingsHighlightCard(highlighted = focusKey == "language") {
                            OrbitGroupedInsetCard {
                                OrbitSettingsKeyValueRow(
                                    label = stringResource(R.string.w2_settings_general_language_row),
                                    value = activeLocaleLabel,
                                    onClick = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                                        {
                                            runCatching {
                                                val intent = Intent(Settings.ACTION_APP_LOCALE_SETTINGS).apply {
                                                    data = Uri.fromParts("package", context.packageName, null)
                                                }
                                                context.startActivity(intent)
                                            }
                                        }
                                    } else {
                                        null
                                    },
                                )
                            }
                        }
                        Text(
                            text = stringResource(R.string.w2_settings_general_language_hint),
                            style = typography.meta,
                            color = colors.fgTertiary,
                            modifier = Modifier.padding(horizontal = OrbitSpacing.xs),
                        )
                    }
                }

                // 4. About
                item(key = "general_about") {
                    Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                        OrbitGroupedSectionHeader(
                            title = stringResource(R.string.w2_settings_general_about_section),
                            modifier = Modifier.semantics { heading() },
                        )
                        OrbitGroupedInsetCard {
                            OrbitSettingsKeyValueRow(
                                label = stringResource(R.string.w2_settings_about_version),
                                value = "${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})",
                            )
                            OrbitSettingsCardDivider()
                            OrbitSettingsKeyValueRow(
                                label = stringResource(R.string.w2_settings_about_encryption),
                                value = stringResource(R.string.w2_settings_about_encryption_value),
                            )
                        }
                    }
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Group 1 · Preferences: Appearance (Strictly 3 Modes · H-58)
// ---------------------------------------------------------------------------

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SettingsAppearanceSubpage(
    appearanceMode: OrbitAppearanceMode,
    stepDisplayMode: FfiStepDisplayMode,
    focusKey: String,
    onSelectAppearance: (OrbitAppearanceMode) -> Unit,
    onSelectStepDisplayMode: (FfiStepDisplayMode) -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()

    val modes = remember {
        listOf(
            OrbitAppearanceMode.SYSTEM to R.string.w2_settings_appearance_system,
            OrbitAppearanceMode.LIGHT to R.string.w2_settings_appearance_light,
            OrbitAppearanceMode.DARK to R.string.w2_settings_appearance_dark,
        )
    }

    val stepDisplayOptions = remember {
        listOf(
            Triple(
                FfiStepDisplayMode.ALWAYS_COLLAPSED,
                R.string.w2_settings_step_display_always_collapsed,
                R.string.w2_settings_step_display_always_collapsed_desc,
            ),
            Triple(
                FfiStepDisplayMode.EXPAND_ACTIVE,
                R.string.w2_settings_step_display_expand_active,
                R.string.w2_settings_step_display_expand_active_desc,
            ),
            Triple(
                FfiStepDisplayMode.ALWAYS_EXPANDED,
                R.string.w2_settings_step_display_always_expanded,
                R.string.w2_settings_step_display_always_expanded_desc,
            ),
        )
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas)
            .navigationBarsPadding(),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_item_appearance),
            onBack = onBack,
        )

        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth(),
            contentAlignment = Alignment.TopCenter,
        ) {
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .widthIn(max = 740.dp)
                    .verticalScroll(rememberScrollState())
                    .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.sm),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.lg),
            ) {
                // 1. Theme
                Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                    OrbitGroupedSectionHeader(
                        title = stringResource(R.string.w2_settings_appearance_theme_section),
                        modifier = Modifier.semantics { heading() },
                    )
                    OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.lg)) {
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md)) {
                            SingleChoiceSegmentedButtonRow(
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                modes.forEachIndexed { index, (mode, labelRes) ->
                                    val selected = appearanceMode == mode
                                    SegmentedButton(
                                        selected = selected,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            onSelectAppearance(mode)
                                        },
                                        shape = SegmentedButtonDefaults.itemShape(
                                            index = index,
                                            count = modes.size,
                                        ),
                                        colors = SegmentedButtonDefaults.colors(
                                            activeContainerColor = colors.primary,
                                            activeContentColor = colors.onPrimary,
                                            inactiveContainerColor = colors.subtleFill,
                                            inactiveContentColor = colors.fgSecondary,
                                            activeBorderColor = colors.hairline,
                                            inactiveBorderColor = colors.hairline,
                                        ),
                                        icon = {},
                                    ) {
                                        Text(
                                            text = stringResource(labelRes),
                                            style = if (selected) typography.subheadSemiBold else typography.subheadMedium,
                                            maxLines = 1,
                                            softWrap = false,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                }
                            }

                            Text(
                                text = stringResource(R.string.w2_settings_appearance_hint),
                                style = typography.meta,
                                color = colors.fgTertiary,
                            )
                        }
                    }
                }

                // 2. Step display (tri-state radio card matching General settings — zero clipping in EN/zh-CN/JA)
                Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                    OrbitGroupedSectionHeader(
                        title = stringResource(R.string.w2_settings_appearance_step_display_section),
                        modifier = Modifier.semantics { heading() },
                    )
                    OrbitSettingsHighlightCard(highlighted = focusKey == "step_display") {
                        OrbitGroupedInsetCard(modifier = Modifier.selectableGroup()) {
                            stepDisplayOptions.forEachIndexed { idx, (mode, titleRes, descRes) ->
                                OrbitSettingsChoiceRow(
                                    title = stringResource(titleRes),
                                    subtitle = stringResource(descRes),
                                    subtitleMaxLines = 3,
                                    selected = stepDisplayMode == mode,
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        onSelectStepDisplayMode(mode)
                                    },
                                )
                                if (idx < stepDisplayOptions.lastIndex) {
                                    OrbitSettingsCardDivider()
                                }
                            }
                        }
                    }
                    Text(
                        text = stringResource(R.string.w2_settings_appearance_step_display_desc),
                        style = typography.meta,
                        color = colors.fgTertiary,
                        modifier = Modifier.padding(horizontal = OrbitSpacing.xs),
                    )
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Group 1 · Preferences: Notifications (Pruned per H-53 — NO raw FCM token card!)
// ---------------------------------------------------------------------------

private fun FfiPushPreferences.toPushPreferences(): PushPreferences = PushPreferences(
    enabled = enabled,
    notifyPermissionRequired = notifyPermissionRequired,
    notifyTurnCompleted = notifyTurnCompleted,
    notifyAgentError = notifyAgentError,
    notifyGoalFinished = notifyGoalFinished,
    notifyTimerFired = notifyTimerFired,
    includeMessagePreview = includeMessagePreview,
    quietHoursEnabled = quietHoursEnabled,
    quietStartHour = quietStartHour,
    quietEndHour = quietEndHour,
    pushGatewayUrl = pushGatewayUrl,
    hasGatewayAuthToken = hasGatewayAuthToken,
)

private fun defaultPushPreferences(): PushPreferences = PushPreferences(
    enabled = true,
    notifyPermissionRequired = true,
    notifyTurnCompleted = true,
    notifyAgentError = true,
    notifyGoalFinished = true,
    notifyTimerFired = true,
    includeMessagePreview = true,
    quietHoursEnabled = false,
    quietStartHour = 22u,
    quietEndHour = 7u,
    pushGatewayUrl = null,
    hasGatewayAuthToken = false,
)

@Composable
internal fun SettingsNotificationsSubpage(
    store: OrbitAndroidStore?,
    liveUi: OrbitUiState?,
    hostId: String,
    onShowToast: (String) -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val haptics = rememberOrbitHaptics()
    val scope = rememberCoroutineScope()

    var osNotificationsEnabled by remember(context) {
        mutableStateOf(OrbitNotificationHelper.hasNotificationPermission(context))
    }
    var requestedPermissionOnce by remember { mutableStateOf(false) }

    var prefs by remember(hostId) {
        mutableStateOf(
            liveUi?.pushDevicesSnapshot?.preferences?.toPushPreferences()
                ?: defaultPushPreferences()
        )
    }
    var saving by remember(hostId) { mutableStateOf(false) }
    var requestSeq by remember(hostId) { mutableIntStateOf(0) }
    var saveSeq by remember(hostId) { mutableIntStateOf(0) }

    DisposableEffect(lifecycleOwner, context) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                osNotificationsEnabled = OrbitNotificationHelper.hasNotificationPermission(context)
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    fun openSystemNotificationSettings() {
        runCatching {
            val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
            }
            context.startActivity(intent)
        }
    }

    val notifPermissionLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.RequestPermission(),
    ) { granted ->
        osNotificationsEnabled = granted || OrbitNotificationHelper.hasNotificationPermission(context)
        if (!osNotificationsEnabled) {
            openSystemNotificationSettings()
        }
    }

    suspend fun loadPushPrefs() {
        if (store == null || hostId.isBlank()) return
        requestSeq += 1
        val mySeq = requestSeq
        val outcome = store.runScopedCoreRpc(
            hostId = hostId,
            fallbackError = "Failed to load notification preferences",
        ) { activeCore, hid ->
            activeCore.listPushDevices(hid)
        }
        if (outcome is OrbitScopedOutcome.Success && mySeq == requestSeq) {
            prefs = outcome.value.preferences.toPushPreferences()
        }
    }

    LaunchedEffect(hostId, store) {
        loadPushPrefs()
    }

    fun persistPrefs(updated: PushPreferences) {
        prefs = updated
        requestSeq += 1
        if (store == null || hostId.isBlank()) return
        saveSeq += 1
        val mySaveSeq = saveSeq
        val myReqSeq = requestSeq
        scope.launch {
            saving = true
            try {
                val outcome = store.runScopedCoreRpc(
                    hostId = hostId,
                    fallbackError = "Failed to save notification preferences",
                ) { activeCore, hid ->
                    activeCore.updatePushPreferences(
                        hostId = hid,
                        req = UpdatePushPreferencesRequest(
                            preferences = updated,
                            gatewayAuthToken = null,
                            keepExistingGatewayToken = true,
                        ),
                    )
                }
                when (outcome) {
                    is OrbitScopedOutcome.Success -> {
                        if (myReqSeq == requestSeq) {
                            prefs = outcome.value.preferences.toPushPreferences()
                        }
                        store.refreshPushDevices(hostId)
                    }
                    is OrbitScopedOutcome.Failure -> {
                        haptics.perform(OrbitHapticTier.WARNING)
                        onShowToast(outcome.message)
                    }
                    OrbitScopedOutcome.Stale -> Unit
                }
            } finally {
                if (mySaveSeq == saveSeq) {
                    saving = false
                }
            }
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas)
            .navigationBarsPadding(),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_item_notifications),
            onBack = onBack,
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "notifications::$hostId",
            onRefresh = { loadPushPrefs() },
            modifier = Modifier.weight(1f),
        ) {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.TopCenter,
            ) {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxSize()
                        .widthIn(max = 740.dp),
                    contentPadding = PaddingValues(
                        start = OrbitSpacing.lg,
                        end = OrbitSpacing.lg,
                        top = OrbitSpacing.xs,
                        bottom = OrbitSpacing.xl,
                    ),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                ) {
                    if (!osNotificationsEnabled) {
                        item(key = "notif_os_banner") {
                            OrbitGroupedInsetCard(
                                contentPadding = PaddingValues(OrbitSpacing.lg),
                            ) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Bell,
                                        contentDescription = null,
                                        tint = colors.warning,
                                        size = 18.dp,
                                    )
                                    Text(
                                        text = stringResource(R.string.w2_settings_notif_system_disabled),
                                        style = typography.subheadMedium,
                                        color = colors.fgPrimary,
                                        modifier = Modifier.weight(1f),
                                    )
                                    OrbitCompactActionPill(
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.ACTION)
                                            if (!requestedPermissionOnce &&
                                                Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
                                            ) {
                                                requestedPermissionOnce = true
                                                notifPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                                            } else {
                                                openSystemNotificationSettings()
                                            }
                                        },
                                        containerColor = colors.primary,
                                        horizontalPadding = 12.dp,
                                        verticalPadding = 6.dp,
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_settings_notif_system_enable_cta),
                                            style = typography.metaSemiBold,
                                            color = colors.onPrimary,
                                        )
                                    }
                                }
                            }
                        }
                    }

                    item(key = "notif_preferences_card") {
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                            OrbitGroupedSectionHeader(
                                title = stringResource(R.string.w2_settings_notif_alerts_section),
                                modifier = Modifier.semantics { heading() },
                            )
                            OrbitGroupedInsetCard {
                                OrbitSettingsToggleRow(
                                    title = stringResource(R.string.w2_settings_notif_master),
                                    checked = prefs.enabled,
                                    enabled = !saving,
                                    onCheckedChange = { persistPrefs(prefs.copy(enabled = it)) },
                                )
                                OrbitSettingsCardDivider()
                                OrbitSettingsToggleRow(
                                    title = stringResource(R.string.w2_settings_notif_permissions),
                                    checked = prefs.notifyPermissionRequired,
                                    enabled = prefs.enabled && !saving,
                                    onCheckedChange = { persistPrefs(prefs.copy(notifyPermissionRequired = it)) },
                                )
                                OrbitSettingsCardDivider()
                                OrbitSettingsToggleRow(
                                    title = stringResource(R.string.w2_settings_notif_turns),
                                    checked = prefs.notifyTurnCompleted,
                                    enabled = prefs.enabled && !saving,
                                    onCheckedChange = { persistPrefs(prefs.copy(notifyTurnCompleted = it)) },
                                )
                                OrbitSettingsCardDivider()
                                OrbitSettingsToggleRow(
                                    title = stringResource(R.string.w2_settings_notif_errors),
                                    checked = prefs.notifyAgentError,
                                    enabled = prefs.enabled && !saving,
                                    onCheckedChange = { persistPrefs(prefs.copy(notifyAgentError = it)) },
                                )
                                OrbitSettingsCardDivider()
                                OrbitSettingsToggleRow(
                                    title = stringResource(R.string.w2_settings_notif_goals),
                                    checked = prefs.notifyGoalFinished,
                                    enabled = prefs.enabled && !saving,
                                    onCheckedChange = { persistPrefs(prefs.copy(notifyGoalFinished = it)) },
                                )
                                OrbitSettingsCardDivider()
                                OrbitSettingsToggleRow(
                                    title = stringResource(R.string.w2_settings_notif_timers),
                                    checked = prefs.notifyTimerFired,
                                    enabled = prefs.enabled && !saving,
                                    onCheckedChange = { persistPrefs(prefs.copy(notifyTimerFired = it)) },
                                )
                                OrbitSettingsCardDivider()
                                OrbitSettingsToggleRow(
                                    title = stringResource(R.string.w2_settings_notif_preview),
                                    checked = prefs.includeMessagePreview,
                                    enabled = prefs.enabled && !saving,
                                    onCheckedChange = { persistPrefs(prefs.copy(includeMessagePreview = it)) },
                                )
                            }
                            Text(
                                text = stringResource(R.string.w2_settings_notif_hint),
                                style = typography.meta,
                                color = colors.fgTertiary,
                                modifier = Modifier.padding(horizontal = OrbitSpacing.xs),
                            )
                        }
                    }
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Group 2 · Fleet & Sync: Hosts & Host Detail (with Pairing Export + Mesh + PTR)
// ---------------------------------------------------------------------------

@Composable
internal fun SettingsHostsSubpage(
    store: OrbitAndroidStore?,
    hosts: List<FfiHostCard>,
    selectedHostId: String?,
    onInspectHost: (String) -> Unit,
    onPairNewHost: () -> Unit,
    onShowToast: (String) -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val focusManager = LocalFocusManager.current
    val haptics = rememberOrbitHaptics()
    val scope = rememberCoroutineScope()

    val compactHostLabels = remember(hosts) {
        hosts.associate { host -> host.hostId to formatCompactHostCardLabel(host, hosts) }
    }
    val initialRelayUrl = remember(hosts) {
        hosts.firstOrNull { !it.relayUrl.isNullOrBlank() }?.relayUrl.orEmpty()
    }
    var fleetRelayDraft by remember { mutableStateOf(initialRelayUrl) }
    var relayDraftDirty by remember { mutableStateOf(false) }
    LaunchedEffect(initialRelayUrl) {
        if (!relayDraftDirty) {
            fleetRelayDraft = initialRelayUrl
        }
    }
    var applyingRelay by remember { mutableStateOf(false) }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas)
            .imePadding()
            .navigationBarsPadding(),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_item_hosts),
            onBack = onBack,
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "hosts_list",
            onRefresh = {
                store?.reloadFleet()
            },
            modifier = Modifier.weight(1f),
        ) {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.TopCenter,
            ) {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxSize()
                        .widthIn(max = 740.dp),
                    contentPadding = PaddingValues(
                        start = OrbitSpacing.lg,
                        end = OrbitSpacing.lg,
                        top = OrbitSpacing.xs,
                        bottom = OrbitSpacing.xl,
                    ),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.lg),
                ) {
                    item(key = "hosts_paired_card") {
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                            OrbitGroupedSectionHeader(
                                title = stringResource(R.string.w2_settings_hosts_paired_section),
                                modifier = Modifier.semantics { heading() },
                            )
                            OrbitGroupedInsetCard {
                                if (hosts.isEmpty()) {
                                    Box(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                                        contentAlignment = Alignment.CenterStart,
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_settings_hosts_empty),
                                            style = typography.subhead,
                                            color = colors.fgTertiary,
                                        )
                                    }
                                    OrbitSettingsCardDivider()
                                } else {
                                    hosts.forEach { host ->
                                        val isActive = host.hostId == selectedHostId
                                        val statusColor = hostConnectionDotColor(host.connectionState, colors)
                                        val compactLabel = compactHostLabels[host.hostId]
                                            ?: formatCompactHostCardLabel(host, hosts)
                                        val detailLine = buildString {
                                            append(
                                                OrbitFormatters.topBarConnectionLabel(
                                                    host.connectionState,
                                                    host.viaSshTunnel,
                                                )
                                            )
                                            host.lastPingMs?.let { append(" · ${it}ms") }
                                            host.daemonVersion?.takeIf { it.isNotBlank() }?.let { raw ->
                                                append(" · ")
                                                append(if (raw.startsWith("v")) raw else "v$raw")
                                            }
                                        }

                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = 56.dp)
                                                .clickable(role = Role.Button) {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    onInspectHost(host.hostId)
                                                }
                                                .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                                        ) {
                                            Box(
                                                modifier = Modifier.size(20.dp),
                                                contentAlignment = Alignment.Center,
                                            ) {
                                                Box(
                                                    modifier = Modifier
                                                        .size(8.dp)
                                                        .clip(CircleShape)
                                                        .background(statusColor),
                                                )
                                            }
                                            Column(
                                                modifier = Modifier.weight(1f),
                                                verticalArrangement = Arrangement.spacedBy(2.dp),
                                            ) {
                                                Row(
                                                    verticalAlignment = Alignment.CenterVertically,
                                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                                ) {
                                                    Text(
                                                        text = compactLabel,
                                                        style = typography.subheadMedium,
                                                        color = colors.fgPrimary,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.MiddleEllipsis,
                                                        modifier = Modifier.weight(1f, fill = false),
                                                    )
                                                    if (isActive && hosts.size > 1) {
                                                        OrbitSettingsBadgePill(
                                                            label = stringResource(R.string.w2_settings_hosts_active_badge),
                                                            color = colors.fgSecondary,
                                                            backgroundColor = colors.subtleFill,
                                                        )
                                                    }
                                                }
                                                Text(
                                                    text = detailLine,
                                                    style = typography.meta,
                                                    color = colors.fgTertiary,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.ChevronRight,
                                                contentDescription = null,
                                                tint = colors.fgTertiary,
                                                size = 14.dp,
                                            )
                                        }
                                        OrbitSettingsInsetDivider(startPaddingDp = 48)
                                    }
                                }

                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = OrbitSpacing.touchTarget)
                                        .clickable(role = Role.Button) {
                                            haptics.perform(OrbitHapticTier.ACTION)
                                            onPairNewHost()
                                        }
                                        .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                                ) {
                                    Box(
                                        modifier = Modifier.size(20.dp),
                                        contentAlignment = Alignment.Center,
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.QrCode,
                                            contentDescription = null,
                                            tint = colors.primary,
                                            size = 16.dp,
                                        )
                                    }
                                    Text(
                                        text = stringResource(R.string.w2_settings_pair_new_host),
                                        style = typography.subheadMedium,
                                        color = colors.primary,
                                        modifier = Modifier.weight(1f),
                                    )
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

                    if (hosts.isNotEmpty() && store != null) {
                        item(key = "hosts_fleet_relay") {
                            val relaySectionTitle = stringResource(R.string.w2_settings_fleet_relay_section)
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                                OrbitGroupedSectionHeader(
                                    title = relaySectionTitle,
                                    modifier = Modifier.semantics { heading() },
                                )
                                OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.lg)) {
                                    Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                        Text(
                                            text = stringResource(R.string.w2_settings_fleet_relay_hint),
                                            style = typography.meta,
                                            color = colors.fgTertiary,
                                        )
                                        Box(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = 42.dp)
                                                .clip(RoundedCornerShape(10.dp))
                                                .background(colors.subtleFill)
                                                .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                            contentAlignment = Alignment.CenterStart,
                                        ) {
                                            if (fleetRelayDraft.isEmpty()) {
                                                Text(
                                                    text = stringResource(R.string.w2_settings_relay_placeholder),
                                                    style = typography.code,
                                                    color = colors.fgTertiary,
                                                )
                                            }
                                            BasicTextField(
                                                value = fleetRelayDraft,
                                                onValueChange = {
                                                    fleetRelayDraft = it
                                                    relayDraftDirty = true
                                                },
                                                singleLine = true,
                                                textStyle = typography.code.copy(color = colors.fgPrimary),
                                                cursorBrush = SolidColor(colors.primary),
                                                modifier = Modifier
                                                    .fillMaxWidth()
                                                    .semantics { contentDescription = relaySectionTitle },
                                            )
                                        }
                                        Button(
                                            onClick = {
                                                val firstHostId = hosts.firstOrNull()?.hostId ?: return@Button
                                                val trimmedRelay = fleetRelayDraft.trim()
                                                focusManager.clearFocus()
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                applyingRelay = true
                                                scope.launch {
                                                    try {
                                                        val res = store.runScopedCoreRpc(
                                                            hostId = firstHostId,
                                                            fallbackError = "Failed to apply fleet relay URL",
                                                        ) { activeCore, _ ->
                                                            activeCore.applyRelayToFleet(trimmedRelay)
                                                        }
                                                        when (res) {
                                                            is OrbitScopedOutcome.Success -> {
                                                                haptics.perform(OrbitHapticTier.SUCCESS)
                                                                fleetRelayDraft = trimmedRelay
                                                                relayDraftDirty = false
                                                                store.reloadFleet()
                                                                onShowToast(
                                                                    context.getString(
                                                                        R.string.w2_settings_apply_relay_done,
                                                                        res.value.toInt(),
                                                                    )
                                                                )
                                                            }
                                                            is OrbitScopedOutcome.Failure -> {
                                                                haptics.perform(OrbitHapticTier.WARNING)
                                                                onShowToast(res.message)
                                                            }
                                                            OrbitScopedOutcome.Stale -> Unit
                                                        }
                                                    } finally {
                                                        applyingRelay = false
                                                    }
                                                }
                                            },
                                            enabled = !applyingRelay,
                                            shape = RoundedCornerShape(10.dp),
                                            colors = orbitSettingsPrimaryButtonColors(colors),
                                            elevation = null,
                                            contentPadding = PaddingValues(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = OrbitSpacing.touchTarget),
                                        ) {
                                            if (applyingRelay) {
                                                CircularProgressIndicator(
                                                    modifier = Modifier.size(16.dp),
                                                    strokeWidth = 2.dp,
                                                    color = colors.fgTertiary,
                                                )
                                            } else {
                                                Text(
                                                    text = stringResource(R.string.w2_settings_apply_relay_fleet),
                                                    style = typography.subheadSemiBold,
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
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SettingsHostDetailSubpage(
    store: OrbitAndroidStore?,
    host: FfiHostCard?,
    isActiveHost: Boolean,
    allHosts: List<FfiHostCard> = emptyList(),
    onReconnect: () -> Unit,
    onSwitchHost: () -> Unit,
    onSave: (
        customName: String?,
        routeMode: FfiHostRouteMode,
        customDirectEndpoint: String?,
        relayUrl: String?,
    ) -> Unit,
    onRemove: () -> Unit,
    onShowToast: (String) -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val focusManager = LocalFocusManager.current
    val haptics = rememberOrbitHaptics()
    val scope = rememberCoroutineScope()

    if (host == null) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .background(colors.groupedCanvas)
                .navigationBarsPadding(),
        ) {
            OrbitSettingsTopBar(
                title = stringResource(R.string.w2_settings_item_hosts),
                onBack = onBack,
            )
            Box(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
                    .padding(OrbitSpacing.xl),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = stringResource(R.string.w2_settings_host_not_found),
                    style = typography.subhead,
                    color = colors.fgTertiary,
                )
            }
        }
        return
    }

    val selectableRouteModes = remember {
        listOf(FfiHostRouteMode.AUTO, FfiHostRouteMode.DIRECT_ONLY, FfiHostRouteMode.RELAY_ONLY)
    }

    var customName by remember(host.hostId) { mutableStateOf(host.customName.orEmpty()) }
    var routeMode by remember(host.hostId) {
        mutableStateOf(
            if (host.routeMode == FfiHostRouteMode.SSH_TUNNEL) FfiHostRouteMode.AUTO else host.routeMode
        )
    }
    var directEndpoint by remember(host.hostId) { mutableStateOf(host.customDirectEndpoint.orEmpty()) }
    var relayUrl by remember(host.hostId) { mutableStateOf(host.relayUrl.orEmpty()) }
    var meshParticipate by remember(host.hostId, host.meshParticipate) {
        mutableStateOf(host.meshParticipate)
    }
    var updatingMesh by remember(host.hostId) { mutableStateOf(false) }

    var showRemoveConfirm by remember { mutableStateOf(false) }
    var showPairingDialog by remember(host.hostId) { mutableStateOf(false) }
    var exportedPairingUri by remember(host.hostId) { mutableStateOf<String?>(null) }
    var pairingQrBitmap by remember(host.hostId) { mutableStateOf<ImageBitmap?>(null) }
    var exportingPairing by remember(host.hostId) { mutableStateOf(false) }

    val compactHostLabel = remember(host, allHosts) {
        formatCompactHostCardLabel(host, allHosts)
    }
    val statusColor = hostConnectionDotColor(host.connectionState, colors)
    val statusText = OrbitFormatters.connectionLabel(host.connectionState, host.viaSshTunnel)
    val pingText = host.lastPingMs?.let { "$it ms" } ?: "—"
    val daemonSummary = remember(host.daemonVersion, host.osArch) {
        listOfNotNull(
            host.daemonVersion?.takeIf { it.isNotBlank() }?.let { if (it.startsWith("v")) it else "v$it" },
            host.osArch?.takeIf { it.isNotBlank() },
        ).joinToString(" · ").ifEmpty { "—" }
    }

    if (showRemoveConfirm) {
        AlertDialog(
            onDismissRequest = { showRemoveConfirm = false },
            containerColor = colors.elevated,
            titleContentColor = colors.fgPrimary,
            textContentColor = colors.fgSecondary,
            title = {
                Text(
                    text = stringResource(R.string.w2_settings_host_remove_title, compactHostLabel),
                    style = typography.title,
                )
            },
            text = {
                Text(
                    text = stringResource(R.string.w2_settings_host_remove_msg),
                    style = typography.subhead,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showRemoveConfirm = false
                        haptics.perform(OrbitHapticTier.WARNING)
                        onRemove()
                    },
                ) {
                    Text(
                        text = stringResource(R.string.w2_settings_action_delete),
                        color = colors.dangerRemoved,
                        style = typography.subheadSemiBold,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { showRemoveConfirm = false }) {
                    Text(
                        text = stringResource(R.string.w2_settings_action_cancel),
                        color = colors.fgSecondary,
                        style = typography.subheadMedium,
                    )
                }
            },
        )
    }

    if (showPairingDialog) {
        AlertDialog(
            onDismissRequest = { showPairingDialog = false },
            properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
            containerColor = colors.elevated,
            titleContentColor = colors.fgPrimary,
            textContentColor = colors.fgSecondary,
            title = {
                Text(
                    text = stringResource(R.string.w2_settings_host_pairing_section),
                    style = typography.title,
                )
            },
            text = {
                Column(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                ) {
                    val bmp = pairingQrBitmap
                    if (exportingPairing) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(28.dp),
                            strokeWidth = 2.5.dp,
                            color = colors.primary,
                        )
                    } else if (bmp != null) {
                        Box(
                            modifier = Modifier
                                .fillMaxWidth(0.85f)
                                .aspectRatio(1f)
                                .clip(RoundedCornerShape(12.dp))
                                .background(Color.White)
                                .padding(10.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Image(
                                bitmap = bmp,
                                contentDescription = stringResource(R.string.w2_settings_host_export_pairing),
                                modifier = Modifier.fillMaxSize(),
                            )
                        }
                        Text(
                            text = stringResource(R.string.w2_settings_host_export_pairing_hint),
                            style = typography.meta,
                            color = colors.fgTertiary,
                        )
                    }
                    exportedPairingUri?.let { uri ->
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = OrbitSpacing.touchTarget)
                                .clip(RoundedCornerShape(10.dp))
                                .background(colors.subtleFill)
                                .clickable(role = Role.Button) {
                                    copyToClipboardSensitive(context, "Pairing URI", uri, sensitive = true)
                                    haptics.perform(OrbitHapticTier.SUCCESS)
                                    onShowToast(context.getString(R.string.w2_settings_copied_toast, "Pairing URI"))
                                }
                                .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.Center,
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Copy,
                                contentDescription = null,
                                tint = colors.primary,
                                size = 15.dp,
                            )
                            Spacer(modifier = Modifier.size(6.dp))
                            Text(
                                text = stringResource(R.string.w2_settings_host_copy_uri),
                                style = typography.subheadSemiBold,
                                color = colors.primary,
                            )
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { showPairingDialog = false }) {
                    Text(
                        text = stringResource(R.string.w2_settings_close),
                        color = colors.primary,
                        style = typography.subheadSemiBold,
                    )
                }
            },
        )
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas)
            .imePadding()
            .navigationBarsPadding(),
    ) {
        OrbitSettingsTopBar(
            title = compactHostLabel,
            onBack = onBack,
            titleOverflow = TextOverflow.MiddleEllipsis,
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "host_detail::${host.hostId}",
            onRefresh = {
                store?.reloadFleet()
                store?.runScopedCoreRpc(hostId = host.hostId) { activeCore, hid ->
                    activeCore.refreshHost(hid)
                }
            },
            modifier = Modifier.weight(1f),
        ) {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.TopCenter,
            ) {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxSize()
                        .widthIn(max = 740.dp),
                    contentPadding = PaddingValues(
                        start = OrbitSpacing.lg,
                        end = OrbitSpacing.lg,
                        top = OrbitSpacing.xs,
                        bottom = OrbitSpacing.xl,
                    ),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.lg),
                ) {
                    // 1. Diagnostics
                    item(key = "host_diagnostics") {
                        val pubkeyLabel = stringResource(R.string.w2_settings_host_pubkey)
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                            OrbitGroupedSectionHeader(
                                title = stringResource(R.string.w2_settings_host_diagnostics),
                                modifier = Modifier.semantics { heading() },
                            )
                            OrbitGroupedInsetCard {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = OrbitSpacing.touchTarget)
                                        .padding(horizontal = OrbitSpacing.lg, vertical = 4.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    Box(
                                        modifier = Modifier
                                            .size(8.dp)
                                            .clip(CircleShape)
                                            .background(statusColor),
                                    )
                                    Text(
                                        text = statusText,
                                        style = typography.subheadMedium,
                                        color = colors.fgPrimary,
                                        maxLines = 2,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                    OrbitCompactActionPill(
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.ACTION)
                                            onReconnect()
                                        },
                                        containerColor = colors.subtleFill,
                                        minVisualHeight = 32.dp,
                                        horizontalPadding = 10.dp,
                                        verticalPadding = 6.dp,
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.RefreshCw,
                                            contentDescription = null,
                                            tint = colors.primary,
                                            size = 13.dp,
                                        )
                                        Text(
                                            text = stringResource(R.string.w2_settings_host_reconnect),
                                            style = typography.metaSemiBold,
                                            color = colors.primary,
                                        )
                                    }
                                }

                                OrbitSettingsCardDivider()
                                OrbitSettingsKeyValueRow(
                                    label = stringResource(R.string.w2_settings_host_latency),
                                    value = pingText,
                                )
                                OrbitSettingsCardDivider()
                                OrbitSettingsKeyValueRow(
                                    label = stringResource(R.string.w2_settings_host_daemon),
                                    value = daemonSummary,
                                )
                                OrbitSettingsCardDivider()
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = OrbitSpacing.touchTarget)
                                        .clickable(role = Role.Button) {
                                            copyToClipboardSensitive(
                                                context = context,
                                                label = pubkeyLabel,
                                                value = host.daemonPubkeyB64,
                                            )
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            onShowToast(
                                                context.getString(R.string.w2_settings_copied_toast, pubkeyLabel)
                                            )
                                        }
                                        .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    Text(
                                        text = pubkeyLabel,
                                        style = typography.subhead,
                                        color = colors.fgPrimary,
                                        maxLines = 2,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f, fill = false),
                                    )
                                    Text(
                                        text = "${host.daemonPubkeyB64.take(16)}…",
                                        style = typography.code,
                                        color = colors.fgTertiary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        textAlign = TextAlign.End,
                                        modifier = Modifier.weight(1f),
                                    )
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Copy,
                                        contentDescription = stringResource(R.string.w2_settings_action_copy),
                                        tint = colors.fgTertiary,
                                        size = 14.dp,
                                    )
                                }

                                host.lastError?.takeIf { it.isNotBlank() }?.let { err ->
                                    OrbitSettingsCardDivider()
                                    Text(
                                        text = err,
                                        style = typography.code,
                                        color = colors.dangerRemoved,
                                        modifier = Modifier.padding(
                                            horizontal = OrbitSpacing.lg,
                                            vertical = OrbitSpacing.sm,
                                        ),
                                    )
                                }

                                if (!isActiveHost) {
                                    OrbitSettingsCardDivider()
                                    Box(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .clickable(role = Role.Button) {
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                onSwitchHost()
                                            }
                                            .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                                        contentAlignment = Alignment.CenterStart,
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_settings_host_switch),
                                            style = typography.subheadMedium,
                                            color = colors.primary,
                                        )
                                    }
                                }
                            }
                        }
                    }

                    // 2. Fleet Mesh Participation + Share Pairing QR (H-51, H-54)
                    if (store != null) {
                        item(key = "host_mesh_and_pairing") {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_settings_host_mesh_section),
                                    modifier = Modifier.semantics { heading() },
                                )
                                OrbitGroupedInsetCard {
                                    OrbitSettingsToggleRow(
                                        title = stringResource(R.string.w2_settings_host_mesh_participate),
                                        subtitle = stringResource(R.string.w2_settings_host_mesh_desc),
                                        checked = meshParticipate,
                                        enabled = !updatingMesh,
                                        onCheckedChange = { next ->
                                            meshParticipate = next
                                            updatingMesh = true
                                            scope.launch {
                                                try {
                                                    val res = store.runScopedCoreRpc(
                                                        hostId = host.hostId,
                                                        fallbackError = "Failed to update mesh participation",
                                                    ) { activeCore, hid ->
                                                        activeCore.setHostMeshParticipate(hid, next)
                                                    }
                                                    when (res) {
                                                        is OrbitScopedOutcome.Success -> {
                                                            meshParticipate = res.value.meshParticipate
                                                            store.reloadFleet()
                                                        }
                                                        is OrbitScopedOutcome.Failure -> {
                                                            meshParticipate = !next
                                                            haptics.perform(OrbitHapticTier.WARNING)
                                                            onShowToast(res.message)
                                                        }
                                                        OrbitScopedOutcome.Stale -> Unit
                                                    }
                                                } finally {
                                                    updatingMesh = false
                                                }
                                            }
                                        },
                                    )
                                    OrbitSettingsCardDivider()
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .clickable(role = Role.Button) {
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                showPairingDialog = true
                                                exportingPairing = true
                                                exportedPairingUri = null
                                                pairingQrBitmap = null
                                                scope.launch {
                                                    try {
                                                        val res = store.exportHostPairingUri(host.hostId)
                                                        when (res) {
                                                            is OrbitScopedOutcome.Success -> {
                                                                exportedPairingUri = res.value
                                                                pairingQrBitmap = encodeQrBitmap(res.value)
                                                            }
                                                            is OrbitScopedOutcome.Failure -> {
                                                                showPairingDialog = false
                                                                haptics.perform(OrbitHapticTier.WARNING)
                                                                onShowToast(res.message)
                                                            }
                                                            OrbitScopedOutcome.Stale -> {
                                                                showPairingDialog = false
                                                            }
                                                        }
                                                    } finally {
                                                        exportingPairing = false
                                                    }
                                                }
                                            }
                                            .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.QrCode,
                                            contentDescription = null,
                                            tint = colors.primary,
                                            size = 17.dp,
                                        )
                                        Text(
                                            text = stringResource(R.string.w2_settings_host_export_pairing),
                                            style = typography.subheadMedium,
                                            color = colors.primary,
                                            modifier = Modifier.weight(1f),
                                        )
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

                    // 3. Connection Configuration
                    item(key = "host_connection") {
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                            OrbitGroupedSectionHeader(
                                title = stringResource(R.string.w2_settings_host_connection),
                                modifier = Modifier.semantics { heading() },
                            )
                            OrbitGroupedInsetCard {
                                Column(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.md),
                                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp),
                                ) {
                                    Text(
                                        text = stringResource(R.string.w2_settings_host_route_mode),
                                        style = typography.metaMedium,
                                        color = colors.fgSecondary,
                                    )
                                    SingleChoiceSegmentedButtonRow(
                                        modifier = Modifier.fillMaxWidth(),
                                    ) {
                                        selectableRouteModes.forEachIndexed { idx, mode ->
                                            val selected = routeMode == mode
                                            SegmentedButton(
                                                selected = selected,
                                                onClick = {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    routeMode = mode
                                                },
                                                shape = SegmentedButtonDefaults.itemShape(
                                                    index = idx,
                                                    count = selectableRouteModes.size,
                                                ),
                                                colors = SegmentedButtonDefaults.colors(
                                                    activeContainerColor = colors.primary,
                                                    activeContentColor = colors.onPrimary,
                                                    inactiveContainerColor = colors.subtleFill,
                                                    inactiveContentColor = colors.fgSecondary,
                                                    activeBorderColor = colors.hairline,
                                                    inactiveBorderColor = colors.hairline,
                                                ),
                                                icon = {},
                                            ) {
                                                Text(
                                                    text = OrbitFormatters.routeModeLabel(mode),
                                                    style = if (selected) typography.metaSemiBold else typography.metaMedium,
                                                    maxLines = 1,
                                                    softWrap = false,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                        }
                                    }
                                }

                                OrbitSettingsCardDivider()
                                OrbitSettingsTextFieldRow(
                                    label = stringResource(R.string.w2_settings_host_display_name),
                                    placeholder = host.hostname,
                                    value = customName,
                                    isMono = false,
                                    onValueChange = { customName = it },
                                )
                                OrbitSettingsCardDivider()
                                OrbitSettingsTextFieldRow(
                                    label = stringResource(R.string.w2_settings_host_direct_endpoint),
                                    placeholder = host.directEndpoints.firstOrNull() ?: "ws://192.168.1.x:6868",
                                    value = directEndpoint,
                                    isMono = true,
                                    onValueChange = { directEndpoint = it },
                                )
                                OrbitSettingsCardDivider()
                                OrbitSettingsTextFieldRow(
                                    label = stringResource(R.string.w2_settings_host_relay_url),
                                    placeholder = stringResource(R.string.w2_settings_relay_placeholder),
                                    value = relayUrl,
                                    isMono = true,
                                    onValueChange = { relayUrl = it },
                                )
                            }

                            Button(
                                onClick = {
                                    focusManager.clearFocus()
                                    haptics.perform(OrbitHapticTier.ACTION)
                                    onSave(
                                        customName.trim().ifBlank { null },
                                        routeMode,
                                        directEndpoint.trim().ifBlank { null },
                                        relayUrl.trim().ifBlank { null },
                                    )
                                },
                                shape = RoundedCornerShape(12.dp),
                                colors = orbitSettingsPrimaryButtonColors(colors),
                                elevation = null,
                                contentPadding = PaddingValues(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget),
                            ) {
                                Text(
                                    text = stringResource(R.string.w2_settings_host_save_reconnect),
                                    style = typography.subheadSemiBold,
                                )
                            }
                        }
                    }

                    // 4. Danger Zone
                    item(key = "host_remove_danger") {
                        OrbitGroupedInsetCard {
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .clickable(role = Role.Button) {
                                        haptics.perform(OrbitHapticTier.WARNING)
                                        showRemoveConfirm = true
                                    }
                                    .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(
                                    text = stringResource(R.string.w2_settings_host_remove),
                                    style = typography.subheadMedium,
                                    color = colors.dangerRemoved,
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}

private suspend fun encodeQrBitmap(uri: String): ImageBitmap? = withContext(Dispatchers.Default) {
    runCatching {
        val matrix = QRCodeWriter().encode(uri, BarcodeFormat.QR_CODE, 512, 512)
        val pixels = IntArray(matrix.width * matrix.height) { i ->
            if (matrix[i % matrix.width, i / matrix.width]) {
                android.graphics.Color.BLACK
            } else {
                android.graphics.Color.WHITE
            }
        }
        Bitmap.createBitmap(pixels, matrix.width, matrix.height, Bitmap.Config.ARGB_8888).asImageBitmap()
    }.getOrNull()
}

// ---------------------------------------------------------------------------
// Group 2 · Fleet & Sync: Inline Pair New Host Subpage (Single-Stack · H-51)
// ---------------------------------------------------------------------------

private val SettingsPairUriRegex = Regex("(orbit://(?:pair|sync-login)[^\\s\"'<>]+)", RegexOption.IGNORE_CASE)
private val SettingsArgsWhitespaceRegex = Regex("\\s+")

private fun readClipboardPairingUri(context: Context): String? {
    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return null
    val raw = cm.primaryClip
        ?.takeIf { it.itemCount > 0 }
        ?.getItemAt(0)
        ?.coerceToText(context)
        ?.toString()
        ?.trim()
        .orEmpty()
    if (raw.isEmpty()) return null
    val matched = SettingsPairUriRegex.find(raw)?.value?.trim() ?: return null
    return matched.takeIf { it.length > "orbit://pair/".length }
}

@Composable
internal fun SettingsPairHostSubpage(
    store: OrbitAndroidStore,
    liveUi: OrbitUiState?,
    focusKey: String,
    onPaired: () -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val focusManager = LocalFocusManager.current
    val haptics = rememberOrbitHaptics()

    var hasCameraPermission by remember {
        mutableStateOf(
            ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
                PackageManager.PERMISSION_GRANTED,
        )
    }
    var scannerExpanded by remember { mutableStateOf(false) }
    var manualUri by remember { mutableStateOf("") }
    var clipboardPairUri by remember { mutableStateOf<String?>(null) }
    var isPairing by remember { mutableStateOf(false) }
    var pairAttemptSeq by remember { mutableIntStateOf(0) }
    var localError by remember { mutableStateOf<String?>(null) }

    val latestStoreError by rememberUpdatedState(liveUi?.lastError)
    val latestOnPaired by rememberUpdatedState(onPaired)

    LaunchedEffect(Unit) {
        clipboardPairUri = readClipboardPairingUri(context)
    }

    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                clipboardPairUri = readClipboardPairingUri(context)
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    LaunchedEffect(liveUi?.lastError) {
        val err = liveUi?.lastError?.takeIf { it.isNotBlank() }
        if (isPairing && err != null) {
            isPairing = false
            localError = err
            haptics.perform(OrbitHapticTier.WARNING)
        }
    }

    LaunchedEffect(pairAttemptSeq) {
        if (pairAttemptSeq > 0) {
            delay(12_000L)
            if (isPairing) {
                isPairing = false
                localError = latestStoreError?.takeIf { it.isNotBlank() }
            }
        }
    }

    val permissionLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.RequestPermission(),
    ) { granted ->
        hasCameraPermission = granted
        scannerExpanded = granted
        if (!granted) {
            localError = "Camera permission is required to scan a pairing QR code."
        }
    }

    fun submitPair(rawUri: String) {
        val trimmed = rawUri.trim()
        if (trimmed.isEmpty() || isPairing) return
        focusManager.clearFocus()
        haptics.perform(OrbitHapticTier.ACTION)
        isPairing = true
        localError = null
        pairAttemptSeq += 1
        store.dismissError()
        store.pairHost(trimmed) {
            isPairing = false
            scannerExpanded = false
            manualUri = ""
            haptics.perform(OrbitHapticTier.SUCCESS)
            latestOnPaired()
        }
    }

    val trimmedUri = manualUri.trim()

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas)
            .imePadding()
            .navigationBarsPadding(),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_pair_new_host),
            onBack = onBack,
        )

        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth(),
            contentAlignment = Alignment.TopCenter,
        ) {
            LazyColumn(
                modifier = Modifier
                    .fillMaxSize()
                    .widthIn(max = 740.dp),
                contentPadding = PaddingValues(
                    start = OrbitSpacing.lg,
                    end = OrbitSpacing.lg,
                    top = OrbitSpacing.xs,
                    bottom = OrbitSpacing.xl,
                ),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.lg),
            ) {
                // 1-Tap Clipboard Pairing Banner when clipboard holds an `orbit://pair` URI
                clipboardPairUri?.let { detectedUri ->
                    item(key = "pair_clipboard_banner") {
                        OrbitGroupedInsetCard(
                            contentPadding = PaddingValues(OrbitSpacing.md),
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .clickable(enabled = !isPairing, role = Role.Button) {
                                        submitPair(detectedUri)
                                    },
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                            ) {
                                Box(
                                    modifier = Modifier
                                        .size(34.dp)
                                        .clip(RoundedCornerShape(8.dp))
                                        .background(colors.primary),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Link2,
                                        contentDescription = null,
                                        tint = colors.onPrimary,
                                        size = 16.dp,
                                    )
                                }
                                Column(
                                    modifier = Modifier.weight(1f),
                                    verticalArrangement = Arrangement.spacedBy(2.dp),
                                ) {
                                    Text(
                                        text = "Pair from Clipboard",
                                        style = typography.subheadSemiBold,
                                        color = colors.fgPrimary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                    Text(
                                        text = detectedUri,
                                        style = typography.code,
                                        color = colors.fgTertiary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                                Box(
                                    modifier = Modifier
                                        .clip(CircleShape)
                                        .background(colors.primary, CircleShape)
                                        .padding(horizontal = 12.dp, vertical = 6.dp),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Text(
                                        text = "Pair",
                                        style = typography.metaSemiBold,
                                        color = colors.onPrimary,
                                    )
                                }
                            }
                        }
                    }
                }

                // Primary QR Scanner CTA or Inline Viewfinder (matches iOS OrbitSettingsPairHostPage)
                item(key = "pair_qr_scanner") {
                    OrbitSettingsHighlightCard(highlighted = focusKey == "pair_host") {
                        if (scannerExpanded && hasCameraPermission) {
                            OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                                Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                    Box(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .height(240.dp)
                                            .clip(RoundedCornerShape(12.dp))
                                            .background(Color.Black, RoundedCornerShape(12.dp))
                                            .border(
                                                OrbitSpacing.hairline,
                                                colors.hairline,
                                                RoundedCornerShape(12.dp),
                                            ),
                                    ) {
                                        ZxingCameraPreview(
                                            onQrDecoded = { decoded ->
                                                if (!isPairing) {
                                                    submitPair(decoded)
                                                }
                                            },
                                        )
                                        Box(
                                            modifier = Modifier
                                                .size(164.dp)
                                                .align(Alignment.Center)
                                                .border(
                                                    1.5.dp,
                                                    Color.White.copy(alpha = 0.72f),
                                                    RoundedCornerShape(14.dp),
                                                ),
                                        )
                                        IconButton(
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                scannerExpanded = false
                                            },
                                            modifier = Modifier
                                                .align(Alignment.TopEnd)
                                                .padding(2.dp),
                                        ) {
                                            Box(
                                                modifier = Modifier
                                                    .size(32.dp)
                                                    .clip(CircleShape)
                                                    .background(colors.scrim.copy(alpha = 0.6f), CircleShape),
                                                contentAlignment = Alignment.Center,
                                            ) {
                                                OrbitLucideIcon(
                                                    iconRes = OrbitLucideIcons.X,
                                                    contentDescription = stringResource(R.string.nav_close),
                                                    tint = Color.White,
                                                    size = 15.dp,
                                                )
                                            }
                                        }
                                    }
                                    Text(
                                        text = "Point your camera at the QR code shown by `orbit pair`.",
                                        style = typography.meta,
                                        color = colors.fgTertiary,
                                    )
                                }
                            }
                        } else {
                            Button(
                                onClick = {
                                    haptics.perform(OrbitHapticTier.ACTION)
                                    localError = null
                                    if (hasCameraPermission) {
                                        scannerExpanded = true
                                    } else {
                                        permissionLauncher.launch(Manifest.permission.CAMERA)
                                    }
                                },
                                enabled = !isPairing,
                                shape = RoundedCornerShape(14.dp),
                                colors = orbitSettingsPrimaryButtonColors(colors),
                                elevation = null,
                                contentPadding = PaddingValues(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.md),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = 52.dp),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = if (hasCameraPermission) OrbitLucideIcons.QrCode else OrbitLucideIcons.Camera,
                                    contentDescription = null,
                                    tint = if (!isPairing) colors.onPrimary else colors.fgTertiary,
                                    size = 18.dp,
                                )
                                Spacer(modifier = Modifier.size(OrbitSpacing.sm))
                                Text(
                                    text = "Scan QR Code",
                                    style = typography.subheadSemiBold,
                                )
                            }
                        }
                    }
                }

                // Manual Pairing URI Input
                item(key = "pair_manual_uri") {
                    Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                        OrbitGroupedSectionHeader(
                            title = "Pairing URI",
                            modifier = Modifier.semantics { heading() },
                        )
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    val inputShape = RoundedCornerShape(10.dp)
                                    Box(
                                        modifier = Modifier
                                            .weight(1f)
                                            .heightIn(min = 40.dp)
                                            .clip(inputShape)
                                            .background(colors.code, inputShape)
                                            .border(OrbitSpacing.hairline, colors.hairline, inputShape)
                                            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                        contentAlignment = Alignment.CenterStart,
                                    ) {
                                        if (manualUri.isEmpty()) {
                                            Text(
                                                text = "orbit://pair/...",
                                                style = typography.code,
                                                color = colors.fgTertiary,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }
                                        BasicTextField(
                                            value = manualUri,
                                            onValueChange = {
                                                manualUri = it
                                                if (localError != null) localError = null
                                            },
                                            singleLine = true,
                                            enabled = !isPairing,
                                            textStyle = typography.code.copy(color = colors.fgPrimary),
                                            cursorBrush = SolidColor(colors.primary),
                                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Go),
                                            keyboardActions = KeyboardActions(
                                                onGo = { submitPair(manualUri) },
                                            ),
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .semantics { contentDescription = "Pairing URI" },
                                        )
                                    }

                                    OrbitCompactActionPill(
                                        onClick = {
                                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                            val clip = cm?.primaryClip
                                                ?.takeIf { it.itemCount > 0 }
                                                ?.getItemAt(0)
                                                ?.coerceToText(context)
                                                ?.toString()
                                                ?.trim()
                                                .orEmpty()
                                            if (clip.isNotEmpty()) {
                                                manualUri = clip
                                                localError = null
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                            }
                                        },
                                        enabled = !isPairing,
                                        containerColor = colors.subtleFill,
                                        minVisualHeight = 34.dp,
                                        horizontalPadding = 12.dp,
                                        verticalPadding = 6.dp,
                                    ) {
                                        Text(
                                            text = "Paste",
                                            style = typography.metaSemiBold,
                                            color = if (!isPairing) colors.fgPrimary else colors.fgTertiary,
                                        )
                                    }
                                }

                                localError?.takeIf { it.isNotBlank() }?.let { err ->
                                    Text(
                                        text = err,
                                        style = typography.meta,
                                        color = colors.dangerRemoved,
                                    )
                                }
                            }
                        }
                        Text(
                            text = "Open Orbit on your computer (or run `orbit pair`) to show a pairing QR code or link.",
                            style = typography.meta,
                            color = colors.fgTertiary,
                            modifier = Modifier.padding(horizontal = OrbitSpacing.xs),
                        )
                    }
                }

                // Pair Host Action Button
                item(key = "pair_submit_action") {
                    val canSubmit = trimmedUri.isNotEmpty() && !isPairing
                    OrbitGroupedInsetCard {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = OrbitSpacing.touchTarget)
                                .clickable(enabled = canSubmit, role = Role.Button) { submitPair(trimmedUri) }
                                .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.Center,
                        ) {
                            if (isPairing) {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(15.dp),
                                    strokeWidth = 1.8.dp,
                                    color = colors.fgPrimary,
                                )
                                Spacer(modifier = Modifier.size(OrbitSpacing.sm))
                            }
                            Text(
                                text = if (isPairing) "Pairing…" else stringResource(R.string.nav_pair_host),
                                style = typography.subheadSemiBold,
                                color = if (canSubmit || isPairing) colors.fgPrimary else colors.fgTertiary,
                            )
                        }
                    }
                }

                // Optional Local Daemon Quick-Connect
                if (liveUi?.localDaemonUri != null) {
                    item(key = "pair_local_daemon") {
                        OrbitGroupedInsetCard {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .clickable(enabled = !isPairing, role = Role.Button) {
                                        haptics.perform(OrbitHapticTier.ACTION)
                                        store.discoverLocalDaemon()
                                    }
                                    .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.Laptop,
                                    contentDescription = null,
                                    tint = colors.fgSecondary,
                                    size = 16.dp,
                                )
                                Text(
                                    text = stringResource(R.string.stage_connect_local),
                                    style = typography.subheadMedium,
                                    color = colors.fgPrimary,
                                    modifier = Modifier.weight(1f),
                                )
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
        }
    }
}

// ---------------------------------------------------------------------------
// Group 2 · Fleet & Sync: Inline Cloud Sync Subpage (Zero Sheet-in-Sheet)
// ---------------------------------------------------------------------------

@Composable
internal fun SettingsCloudSyncSubpage(
    store: OrbitAndroidStore?,
    liveUi: OrbitUiState?,
    fallbackStatus: FfiCloudSyncStatus?,
    onOpenExternalCloudSync: () -> Unit,
    onShowToast: (String) -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    var showDeviceLinkScanner by remember { mutableStateOf(false) }

    if (showDeviceLinkScanner && store != null) {
        DeviceLinkScanner(
            onLink = { uri ->
                showDeviceLinkScanner = false
                store.importCloudSyncDeviceLinkUri(uri)
            },
            onClose = { showDeviceLinkScanner = false },
        )
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas)
            .imePadding()
            .navigationBarsPadding(),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_item_cloud_sync),
            onBack = onBack,
        )

        if (store != null && liveUi != null) {
            CloudSyncContent(
                deviceLinkControls = {
                    DeviceLinkControls(
                        ui = liveUi,
                        store = store,
                        onScan = { showDeviceLinkScanner = true },
                    )
                },
                status = liveUi.cloudSyncStatus ?: fallbackStatus,
                authFlow = liveUi.cloudSyncAuthFlow,
                isBusy = liveUi.cloudSyncBusy,
                errorMessage = liveUi.cloudSyncError,
                onRefreshStatus = { store.refreshCloudSyncStatus() },
                onStartAuthFlow = { provider, serverUrl, openBrowser ->
                    store.startCloudLogin(provider, serverUrl, openBrowser)
                },
                onCancelAuthFlow = { store.cancelCloudLogin() },
                onGeneratePassphrase = { store.generateCloudSyncPassphrase() },
                onUnlockWithPassphrase = { store.unlockCloudSyncWithPassphrase(it) },
                onSyncNow = { store.syncCloudNow() },
                onSetAutoSync = { store.setCloudAutoSync(it) },
                onDisconnect = { store.logoutCloudSync(it) },
                onShowToast = onShowToast,
                modifier = Modifier.weight(1f),
            )
        } else {
            LaunchedEffect(Unit) {
                onOpenExternalCloudSync()
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Group 3 · Agents & Safety: Agents & Models (H-56, H-57)
// ---------------------------------------------------------------------------

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SettingsAgentsModelsSubpage(
    store: OrbitAndroidStore?,
    liveUi: OrbitUiState?,
    hostId: String,
    rootEpoch: Int,
    onShowToast: (String) -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = rememberOrbitHaptics()
    val reducedMotion = rememberReducedMotionEnabled()
    val scope = rememberCoroutineScope()

    var scopedHostDetail by remember(hostId) {
        mutableStateOf(liveUi?.hostDetail?.takeIf { it.host.hostId == hostId })
    }
    var acpAgents by remember(hostId) { mutableStateOf<List<FfiAcpAgentAvailability>>(emptyList()) }
    var cliHarnesses by remember(hostId) { mutableStateOf<List<OrbitCliHarnessStatus>>(emptyList()) }
    var routingSnapshot by remember(hostId) { mutableStateOf<OrbitTaskRoutingSnapshot?>(null) }
    var loadingAcp by remember(hostId) { mutableStateOf(false) }
    var refreshingModelsNow by remember(hostId) { mutableStateOf(false) }
    var updatingAllClis by remember(hostId) { mutableStateOf(false) }
    var updatingHarnessId by remember(hostId) { mutableStateOf<String?>(null) }
    var pullingRecommended by remember(hostId) { mutableStateOf(false) }
    var testingAgentId by remember(hostId) { mutableStateOf<String?>(null) }
    var acpError by remember(hostId) { mutableStateOf<String?>(null) }
    var requestSeq by remember(hostId, rootEpoch) { mutableIntStateOf(0) }

    var expandedPicker by remember(hostId) { mutableStateOf("") } // "", "provider", "model", "effort"
    var showAllProviders by remember(hostId) { mutableStateOf(false) }

    // Modal sheet state for Custom ACP Create (H-56: clean ModalBottomSheet, NOT inline wall!)
    var showCreateAcpSheet by remember { mutableStateOf(false) }
    var customAcpId by remember { mutableStateOf("") }
    var customAcpName by remember { mutableStateOf("") }
    var customAcpCommand by remember { mutableStateOf("") }
    var customAcpArgs by remember { mutableStateOf("") }
    var customAcpError by remember { mutableStateOf<String?>(null) }
    var savingCustomAcp by remember { mutableStateOf(false) }

    var confirmDeleteAcp by remember { mutableStateOf<FfiAcpAgentAvailability?>(null) }

    // Keep scoped hostDetail fresh when liveUi updates for the same host
    LaunchedEffect(liveUi?.hostDetail, hostId) {
        val current = liveUi?.hostDetail
        if (current != null && current.host.hostId == hostId) {
            scopedHostDetail = current
        }
    }

    suspend fun loadPageData(forceRefresh: Boolean) {
        if (store == null || hostId.isBlank()) return
        requestSeq += 1
        val mySeq = requestSeq
        loadingAcp = true
        if (forceRefresh) acpError = null
        try {
            val detailOutcome = store.runScopedCoreRpc(
                hostId = hostId,
                fallbackError = "Failed to refresh providers",
            ) { activeCore, hid ->
                runCatching { activeCore.refreshProviderModels(hid, forceRefresh) }
                activeCore.hostDetail(hid)
            }
            if (mySeq == requestSeq && detailOutcome is OrbitScopedOutcome.Success && detailOutcome.value != null) {
                scopedHostDetail = detailOutcome.value
            }

            // Fast cached list first
            val cachedAcp = store.runScopedCoreRpc(hostId = hostId) { activeCore, hid ->
                activeCore.listAcpAgents(hid)
            }
            if (mySeq == requestSeq && cachedAcp is OrbitScopedOutcome.Success) {
                acpAgents = cachedAcp.value
            }

            // Refresh registry from daemon
            val refreshed = store.runScopedCoreRpc(
                hostId = hostId,
                fallbackError = "Failed to refresh ACP registry",
            ) { activeCore, hid ->
                activeCore.refreshAcpRegistry(hid, null)
            }
            if (mySeq == requestSeq) {
                when (refreshed) {
                    is OrbitScopedOutcome.Success -> {
                        acpAgents = refreshed.value.agents
                        acpError = null
                    }
                    is OrbitScopedOutcome.Failure -> {
                        if (forceRefresh) acpError = refreshed.message
                    }
                    OrbitScopedOutcome.Stale -> Unit
                }
            }

            val harnessesRes = store.listCliHarnesses(hostId = hostId, includeAcp = true)
            if (mySeq == requestSeq && harnessesRes is OrbitScopedOutcome.Success) {
                cliHarnesses = harnessesRes.value
            }
            val routingRes = store.getTaskRoutingSnapshot(hostId = hostId)
            if (mySeq == requestSeq && routingRes is OrbitScopedOutcome.Success) {
                routingSnapshot = routingRes.value
            }
        } finally {
            if (mySeq == requestSeq) {
                loadingAcp = false
            }
        }
    }

    LaunchedEffect(hostId, rootEpoch, store) {
        if (hostId.isNotBlank()) {
            loadPageData(forceRefresh = false)
        }
    }

    // Build provider catalog lists cleanly — NEVER stuck on a single provider!
    val activeDetail: FfiHostDetail? = scopedHostDetail ?: liveUi?.hostDetail?.takeIf { it.host.hostId == hostId }
    val allCatalogs: List<FfiProviderModelCatalog> = remember(activeDetail) {
        val fromHost = activeDetail?.providerCatalogs.orEmpty()
        if (fromHost.isNotEmpty()) {
            fromHost.distinctBy { it.provider }
        } else {
            listOf(
                FfiProviderKind.CLAUDE_CODE,
                FfiProviderKind.CODEX,
                FfiProviderKind.ANTIGRAVITY,
                FfiProviderKind.GEMINI_CLI,
                FfiProviderKind.OPEN_CODE,
                FfiProviderKind.PI,
            ).map { fallbackProviderCatalog(it) }
        }
    }

    val installedProviderKinds: List<FfiProviderKind> = remember(activeDetail, liveUi?.hosts, hostId) {
        val fromDetail = activeDetail?.host?.availableProviders.orEmpty()
        val fromCard = liveUi?.hosts?.firstOrNull { it.hostId == hostId }?.availableProviders.orEmpty()
        (fromDetail.ifEmpty { fromCard }).distinct()
    }

    val installedCatalogs: List<FfiProviderModelCatalog> = remember(allCatalogs, installedProviderKinds) {
        if (installedProviderKinds.isEmpty()) {
            allCatalogs
        } else {
            val byKind = allCatalogs.associateBy { it.provider }
            installedProviderKinds.map { kind -> byKind[kind] ?: fallbackProviderCatalog(kind) }
        }
    }

    val selectableProviders: List<FfiProviderModelCatalog> = remember(installedCatalogs, allCatalogs) {
        installedCatalogs.ifEmpty { allCatalogs }
    }

    val displayedCatalogs: List<FfiProviderModelCatalog> = remember(showAllProviders, allCatalogs, installedCatalogs) {
        if (showAllProviders) allCatalogs else installedCatalogs
    }

    val currentProvider = liveUi?.composer?.provider ?: selectableProviders.firstOrNull()?.provider
        ?: FfiProviderKind.CLAUDE_CODE
    val currentCatalog = remember(activeDetail, currentProvider) {
        OrbitFormatters.catalogFor(activeDetail, currentProvider)
    }
    val currentModelId = liveUi?.composer?.model ?: currentCatalog.configuredDefaultModel
        ?: currentCatalog.models.firstOrNull { it.isDefault }?.id
        ?: currentCatalog.models.firstOrNull()?.id
    val currentModelSpec = remember(currentCatalog, currentModelId) {
        currentCatalog.models.firstOrNull { it.id == currentModelId }
            ?: currentCatalog.models.firstOrNull { it.isDefault }
            ?: currentCatalog.models.firstOrNull()
    }
    val currentModelLabel = remember(currentCatalog, currentModelId) {
        OrbitFormatters.modelLabel(currentCatalog, currentModelId)
    }
    val availableEfforts: List<FfiReasoningEffort> = remember(currentModelSpec) {
        val fromModel = currentModelSpec?.thinkingOptions.orEmpty().map { it.effort }.distinct()
        fromModel.ifEmpty {
            listOf(
                FfiReasoningEffort.LOW,
                FfiReasoningEffort.MEDIUM,
                FfiReasoningEffort.HIGH,
                FfiReasoningEffort.XHIGH,
            )
        }
    }
    val currentEffort = liveUi?.composer?.effort
        ?: OrbitFormatters.resolveEffort(
            spec = currentModelSpec,
            desired = null,
            catalogDefault = currentCatalog.configuredDefaultEffort,
        )

    // Delete Custom ACP confirmation dialog
    confirmDeleteAcp?.let { target ->
        AlertDialog(
            onDismissRequest = { confirmDeleteAcp = null },
            containerColor = colors.elevated,
            titleContentColor = colors.fgPrimary,
            textContentColor = colors.fgSecondary,
            title = {
                Text(
                    text = stringResource(R.string.w2_settings_acp_delete_title, target.spec.name),
                    style = typography.title,
                )
            },
            text = {
                Text(
                    text = stringResource(R.string.w2_settings_acp_delete_msg),
                    style = typography.subhead,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        val removingId = target.spec.id
                        confirmDeleteAcp = null
                        if (store != null && hostId.isNotBlank()) {
                            scope.launch {
                                val res = store.runScopedCoreRpc(
                                    hostId = hostId,
                                    fallbackError = "Failed to remove ACP agent",
                                ) { activeCore, hid ->
                                    activeCore.deleteCustomAcpAgent(hid, removingId)
                                }
                                when (res) {
                                    is OrbitScopedOutcome.Success -> {
                                        requestSeq += 1
                                        acpAgents = res.value
                                        haptics.perform(OrbitHapticTier.WARNING)
                                        onShowToast(context.getString(R.string.w2_settings_acp_deleted_toast))
                                    }
                                    is OrbitScopedOutcome.Failure -> {
                                        haptics.perform(OrbitHapticTier.WARNING)
                                        onShowToast(res.message)
                                    }
                                    OrbitScopedOutcome.Stale -> Unit
                                }
                            }
                        }
                    },
                ) {
                    Text(
                        text = stringResource(R.string.w2_settings_action_delete),
                        color = colors.dangerRemoved,
                        style = typography.subheadSemiBold,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmDeleteAcp = null }) {
                    Text(
                        text = stringResource(R.string.w2_settings_action_cancel),
                        color = colors.fgSecondary,
                        style = typography.subheadMedium,
                    )
                }
            },
        )
    }

    // Modal Bottom Sheet for Adding Custom ACP Agent (H-56)
    if (showCreateAcpSheet) {
        val modalSheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
        ModalBottomSheet(
            onDismissRequest = { if (!savingCustomAcp) showCreateAcpSheet = false },
            sheetState = modalSheetState,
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
                ) {
                    Text(
                        text = stringResource(R.string.w2_settings_acp_add_custom),
                        style = typography.title,
                        color = colors.fgPrimary,
                        modifier = Modifier
                            .weight(1f)
                            .semantics { heading() },
                    )
                    IconButton(
                        onClick = { showCreateAcpSheet = false },
                        enabled = !savingCustomAcp,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.X,
                            contentDescription = stringResource(R.string.w2_settings_close),
                            tint = colors.fgSecondary,
                            size = 18.dp,
                        )
                    }
                }

                customAcpError?.let { err ->
                    OrbitSettingsMessageCard(text = err, isError = true)
                }

                OrbitGroupedInsetCard {
                    OrbitSettingsTextFieldRow(
                        label = stringResource(R.string.w2_settings_acp_id_label),
                        placeholder = stringResource(R.string.w2_settings_acp_id_placeholder),
                        value = customAcpId,
                        isMono = true,
                        onValueChange = { customAcpId = it },
                    )
                    OrbitSettingsCardDivider()
                    OrbitSettingsTextFieldRow(
                        label = stringResource(R.string.w2_settings_acp_name_label),
                        placeholder = stringResource(R.string.w2_settings_acp_name_placeholder),
                        value = customAcpName,
                        isMono = false,
                        onValueChange = { customAcpName = it },
                    )
                    OrbitSettingsCardDivider()
                    OrbitSettingsTextFieldRow(
                        label = stringResource(R.string.w2_settings_acp_cmd_label),
                        placeholder = stringResource(R.string.w2_settings_acp_cmd_placeholder),
                        value = customAcpCommand,
                        isMono = true,
                        onValueChange = { customAcpCommand = it },
                    )
                    OrbitSettingsCardDivider()
                    OrbitSettingsTextFieldRow(
                        label = stringResource(R.string.w2_settings_acp_args_label),
                        placeholder = stringResource(R.string.w2_settings_acp_args_placeholder),
                        value = customAcpArgs,
                        isMono = true,
                        onValueChange = { customAcpArgs = it },
                    )
                }

                val canSave = customAcpId.isNotBlank() &&
                    customAcpName.isNotBlank() &&
                    customAcpCommand.isNotBlank() &&
                    !savingCustomAcp &&
                    store != null &&
                    hostId.isNotBlank()

                Button(
                    onClick = {
                        val activeStore = store ?: return@Button
                        val cleanId = customAcpId.trim()
                        val cleanName = customAcpName.trim()
                        val cleanCmd = customAcpCommand.trim()
                        val cleanArgs = customAcpArgs.trim()
                            .split(SettingsArgsWhitespaceRegex)
                            .filter { it.isNotEmpty() }
                        val spec = FfiAcpAgentSpec(
                            id = cleanId,
                            name = cleanName,
                            description = "",
                            command = cleanCmd,
                            args = cleanArgs,
                            env = emptyMap(),
                            installHint = null,
                            homepage = null,
                            version = null,
                            source = FfiAcpAgentSource.CUSTOM,
                            enabled = true,
                        )
                        savingCustomAcp = true
                        customAcpError = null
                        scope.launch {
                            try {
                                val res = activeStore.runScopedCoreRpc(
                                    hostId = hostId,
                                    fallbackError = "Failed to save custom ACP agent",
                                ) { activeCore, hid ->
                                    activeCore.upsertCustomAcpAgent(hid, spec)
                                }
                                when (res) {
                                    is OrbitScopedOutcome.Success -> {
                                        requestSeq += 1
                                        acpAgents = res.value
                                        showCreateAcpSheet = false
                                        customAcpId = ""
                                        customAcpName = ""
                                        customAcpCommand = ""
                                        customAcpArgs = ""
                                        customAcpError = null
                                        haptics.perform(OrbitHapticTier.SUCCESS)
                                        onShowToast(context.getString(R.string.w2_settings_acp_saved_toast))
                                    }
                                    is OrbitScopedOutcome.Failure -> {
                                        customAcpError = res.message
                                        haptics.perform(OrbitHapticTier.WARNING)
                                    }
                                    OrbitScopedOutcome.Stale -> showCreateAcpSheet = false
                                }
                            } finally {
                                savingCustomAcp = false
                            }
                        }
                    },
                    enabled = canSave,
                    shape = RoundedCornerShape(12.dp),
                    colors = orbitSettingsPrimaryButtonColors(colors),
                    elevation = null,
                    contentPadding = PaddingValues(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitSpacing.touchTarget),
                ) {
                    if (savingCustomAcp) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(16.dp),
                            strokeWidth = 2.dp,
                            color = colors.fgTertiary,
                        )
                    } else {
                        Text(
                            text = stringResource(R.string.w2_settings_action_save),
                            style = typography.subheadSemiBold,
                        )
                    }
                }
                Spacer(modifier = Modifier.height(OrbitSpacing.md))
            }
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas)
            .imePadding()
            .navigationBarsPadding(),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_item_agents_models),
            onBack = onBack,
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "agents_models::$hostId::$rootEpoch",
            onRefresh = { loadPageData(forceRefresh = true) },
            modifier = Modifier.weight(1f),
        ) {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.TopCenter,
            ) {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxSize()
                        .widthIn(max = 740.dp),
                    contentPadding = PaddingValues(
                        start = OrbitSpacing.lg,
                        end = OrbitSpacing.lg,
                        top = OrbitSpacing.xs,
                        bottom = OrbitSpacing.xl,
                    ),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.lg),
                ) {
                    if (hostId.isBlank()) {
                        item(key = "agents_no_host") {
                            OrbitSettingsMessageCard(
                                text = stringResource(R.string.w2_settings_no_host_selected),
                            )
                        }
                    } else {
                        // 1. Default Composer Provider / Model / Effort (ALL 3 interactive!)
                        item(key = "agents_defaults") {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_settings_agents_defaults_section),
                                    modifier = Modifier.semantics { heading() },
                                )
                                OrbitGroupedInsetCard {
                                    // Row 1: Default Provider
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .clickable(role = Role.Button) {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                expandedPicker = if (expandedPicker == "provider") "" else "provider"
                                            }
                                            .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_settings_agents_default_provider),
                                            style = typography.subheadMedium,
                                            color = colors.fgPrimary,
                                            maxLines = 2,
                                            overflow = TextOverflow.Ellipsis,
                                            modifier = Modifier.weight(1f),
                                        )
                                        OrbitProviderIcon(provider = currentProvider, size = 15.dp)
                                        Text(
                                            text = OrbitFormatters.providerLabel(currentProvider),
                                            style = typography.subhead,
                                            color = colors.fgSecondary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                        OrbitLucideIcon(
                                            iconRes = if (expandedPicker == "provider") {
                                                OrbitLucideIcons.ChevronUp
                                            } else {
                                                OrbitLucideIcons.ChevronDown
                                            },
                                            contentDescription = null,
                                            tint = colors.fgTertiary,
                                            size = 14.dp,
                                        )
                                    }

                                    AnimatedVisibility(
                                        visible = expandedPicker == "provider",
                                        enter = expandVertically(animationSpec = OrbitMotion.uiSpec(reducedMotion)) +
                                            fadeIn(animationSpec = OrbitMotion.uiSpec(reducedMotion)),
                                        exit = shrinkVertically(animationSpec = OrbitMotion.exitSpec(reducedMotion)) +
                                            fadeOut(animationSpec = OrbitMotion.exitSpec(reducedMotion)),
                                    ) {
                                        Column(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .background(colors.subtleFill.copy(alpha = 0.55f))
                                                .selectableGroup(),
                                        ) {
                                            selectableProviders.forEach { cat ->
                                                val isSel = cat.provider == currentProvider
                                                Row(
                                                    modifier = Modifier
                                                        .fillMaxWidth()
                                                        .heightIn(min = OrbitSpacing.touchTarget)
                                                        .selectable(
                                                            selected = isSel,
                                                            role = Role.RadioButton,
                                                            onClick = {
                                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                                store?.switchDraftProvider(cat.provider)
                                                                expandedPicker = ""
                                                            },
                                                        )
                                                        .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                                    verticalAlignment = Alignment.CenterVertically,
                                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                                ) {
                                                    OrbitProviderIcon(provider = cat.provider, size = 16.dp)
                                                    Text(
                                                        text = OrbitFormatters.providerLabel(cat.provider),
                                                        style = if (isSel) typography.subheadSemiBold else typography.subhead,
                                                        color = colors.fgPrimary,
                                                        modifier = Modifier.weight(1f),
                                                    )
                                                    if (isSel) {
                                                        OrbitLucideIcon(
                                                            iconRes = OrbitLucideIcons.Check,
                                                            contentDescription = null,
                                                            tint = colors.primary,
                                                            size = 15.dp,
                                                        )
                                                    }
                                                }
                                            }
                                        }
                                    }

                                    OrbitSettingsCardDivider()

                                    // Row 2: Default Model
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .clickable(role = Role.Button) {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                expandedPicker = if (expandedPicker == "model") "" else "model"
                                            }
                                            .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_settings_agents_default_model),
                                            style = typography.subheadMedium,
                                            color = colors.fgPrimary,
                                            maxLines = 2,
                                            overflow = TextOverflow.Ellipsis,
                                            modifier = Modifier.weight(1f),
                                        )
                                        Text(
                                            text = currentModelLabel.ifBlank {
                                                stringResource(R.string.w2_settings_agents_default_auto)
                                            },
                                            style = typography.subhead,
                                            color = colors.fgSecondary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                            modifier = Modifier.widthIn(max = 180.dp),
                                        )
                                        OrbitLucideIcon(
                                            iconRes = if (expandedPicker == "model") {
                                                OrbitLucideIcons.ChevronUp
                                            } else {
                                                OrbitLucideIcons.ChevronDown
                                            },
                                            contentDescription = null,
                                            tint = colors.fgTertiary,
                                            size = 14.dp,
                                        )
                                    }

                                    AnimatedVisibility(
                                        visible = expandedPicker == "model",
                                        enter = expandVertically(animationSpec = OrbitMotion.uiSpec(reducedMotion)) +
                                            fadeIn(animationSpec = OrbitMotion.uiSpec(reducedMotion)),
                                        exit = shrinkVertically(animationSpec = OrbitMotion.exitSpec(reducedMotion)) +
                                            fadeOut(animationSpec = OrbitMotion.exitSpec(reducedMotion)),
                                    ) {
                                        Column(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .background(colors.subtleFill.copy(alpha = 0.55f))
                                                .selectableGroup(),
                                        ) {
                                            currentCatalog.models.forEach { spec ->
                                                val isSel = spec.id == currentModelId
                                                Row(
                                                    modifier = Modifier
                                                        .fillMaxWidth()
                                                        .heightIn(min = OrbitSpacing.touchTarget)
                                                        .selectable(
                                                            selected = isSel,
                                                            role = Role.RadioButton,
                                                            onClick = {
                                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                                val nextEffort = OrbitFormatters.resolveEffort(
                                                                    spec = spec,
                                                                    desired = currentEffort,
                                                                    catalogDefault = currentCatalog.configuredDefaultEffort,
                                                                )
                                                                store?.selectProviderModelAndEffort(
                                                                    provider = currentProvider,
                                                                    model = spec.id,
                                                                    effort = nextEffort,
                                                                )
                                                                expandedPicker = ""
                                                            },
                                                        )
                                                        .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                                    verticalAlignment = Alignment.CenterVertically,
                                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                                ) {
                                                    Column(modifier = Modifier.weight(1f)) {
                                                        Text(
                                                            text = spec.label.ifBlank { spec.id },
                                                            style = if (isSel) typography.subheadSemiBold else typography.subhead,
                                                            color = colors.fgPrimary,
                                                            maxLines = 1,
                                                            overflow = TextOverflow.Ellipsis,
                                                        )
                                                        if (spec.description.isNotBlank()) {
                                                            Text(
                                                                text = spec.description,
                                                                style = typography.meta,
                                                                color = colors.fgTertiary,
                                                                maxLines = 1,
                                                                overflow = TextOverflow.Ellipsis,
                                                            )
                                                        }
                                                    }
                                                    if (isSel) {
                                                        OrbitLucideIcon(
                                                            iconRes = OrbitLucideIcons.Check,
                                                            contentDescription = null,
                                                            tint = colors.primary,
                                                            size = 15.dp,
                                                        )
                                                    }
                                                }
                                            }
                                        }
                                    }

                                    OrbitSettingsCardDivider()

                                    // Row 3: Default Effort
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .clickable(role = Role.Button) {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                expandedPicker = if (expandedPicker == "effort") "" else "effort"
                                            }
                                            .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_settings_agents_default_effort),
                                            style = typography.subheadMedium,
                                            color = colors.fgPrimary,
                                            maxLines = 2,
                                            overflow = TextOverflow.Ellipsis,
                                            modifier = Modifier.weight(1f),
                                        )
                                        Text(
                                            text = currentEffort?.let { OrbitFormatters.effortLabel(it) }
                                                ?: stringResource(R.string.w2_settings_agents_default_auto),
                                            style = typography.subhead,
                                            color = colors.fgSecondary,
                                            maxLines = 1,
                                        )
                                        OrbitLucideIcon(
                                            iconRes = if (expandedPicker == "effort") {
                                                OrbitLucideIcons.ChevronUp
                                            } else {
                                                OrbitLucideIcons.ChevronDown
                                            },
                                            contentDescription = null,
                                            tint = colors.fgTertiary,
                                            size = 14.dp,
                                        )
                                    }

                                    AnimatedVisibility(
                                        visible = expandedPicker == "effort",
                                        enter = expandVertically(animationSpec = OrbitMotion.uiSpec(reducedMotion)) +
                                            fadeIn(animationSpec = OrbitMotion.uiSpec(reducedMotion)),
                                        exit = shrinkVertically(animationSpec = OrbitMotion.exitSpec(reducedMotion)) +
                                            fadeOut(animationSpec = OrbitMotion.exitSpec(reducedMotion)),
                                    ) {
                                        Column(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .background(colors.subtleFill.copy(alpha = 0.55f))
                                                .selectableGroup(),
                                        ) {
                                            availableEfforts.forEach { eff ->
                                                val isSel = eff == currentEffort
                                                Row(
                                                    modifier = Modifier
                                                        .fillMaxWidth()
                                                        .heightIn(min = OrbitSpacing.touchTarget)
                                                        .selectable(
                                                            selected = isSel,
                                                            role = Role.RadioButton,
                                                            onClick = {
                                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                                store?.selectProviderModelAndEffort(
                                                                    provider = currentProvider,
                                                                    model = currentModelId,
                                                                    effort = eff,
                                                                )
                                                                expandedPicker = ""
                                                            },
                                                        )
                                                        .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                                    verticalAlignment = Alignment.CenterVertically,
                                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                                ) {
                                                    Column(modifier = Modifier.weight(1f)) {
                                                        Text(
                                                            text = OrbitFormatters.effortLabel(eff),
                                                            style = if (isSel) typography.subheadSemiBold else typography.subhead,
                                                            color = colors.fgPrimary,
                                                        )
                                                        Text(
                                                            text = OrbitFormatters.effortDescription(eff),
                                                            style = typography.meta,
                                                            color = colors.fgTertiary,
                                                            maxLines = 1,
                                                            overflow = TextOverflow.Ellipsis,
                                                        )
                                                    }
                                                    if (isSel) {
                                                        OrbitLucideIcon(
                                                            iconRes = OrbitLucideIcons.Check,
                                                            contentDescription = null,
                                                            tint = colors.primary,
                                                            size = 15.dp,
                                                        )
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        // 2. Installed Providers Catalog (with versions, one-click CLI updates & model refresh)
                        item(key = "agents_providers_catalog") {
                            val harnessByProvider = remember(cliHarnesses) {
                                cliHarnesses.mapNotNull { h -> h.provider?.let { it to h } }.toMap()
                            }
                            val hasUpdatableCli = remember(cliHarnesses) {
                                cliHarnesses.any { it.installed && it.canUpdate }
                            }
                            val harnessBusy = refreshingModelsNow || updatingAllClis || updatingHarnessId != null
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_settings_agents_catalog_section),
                                    modifier = Modifier.semantics { heading() },
                                    trailing = if (installedProviderKinds.isNotEmpty() &&
                                        allCatalogs.size > installedCatalogs.size
                                    ) {
                                        {
                                            OrbitCompactActionPill(
                                                onClick = {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    showAllProviders = !showAllProviders
                                                },
                                                containerColor = Color.Transparent,
                                                minVisualHeight = 30.dp,
                                                horizontalPadding = 8.dp,
                                                verticalPadding = 6.dp,
                                            ) {
                                                Text(
                                                    text = if (showAllProviders) {
                                                        stringResource(R.string.w2_settings_agents_show_installed)
                                                    } else {
                                                        stringResource(
                                                            R.string.w2_settings_agents_show_all,
                                                            allCatalogs.size,
                                                        )
                                                    },
                                                    style = typography.metaMedium,
                                                    color = colors.primary,
                                                )
                                            }
                                        }
                                    } else {
                                        null
                                    },
                                )
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    OrbitCompactActionPill(
                                        onClick = {
                                            val activeStore = store ?: return@OrbitCompactActionPill
                                            if (harnessBusy) return@OrbitCompactActionPill
                                            refreshingModelsNow = true
                                            haptics.perform(OrbitHapticTier.ACTION)
                                            scope.launch {
                                                try {
                                                    when (val res = activeStore.refreshProviderModelsNow(hostId = hostId, forceRefresh = true)) {
                                                        is OrbitScopedOutcome.Success -> {
                                                            haptics.perform(OrbitHapticTier.SUCCESS)
                                                            val (providers, models) = res.value
                                                            onShowToast(
                                                                context.getString(
                                                                    R.string.w2_settings_agents_models_refreshed,
                                                                    models,
                                                                    providers,
                                                                ),
                                                            )
                                                            loadPageData(forceRefresh = false)
                                                        }
                                                        is OrbitScopedOutcome.Failure -> {
                                                            haptics.perform(OrbitHapticTier.WARNING)
                                                            onShowToast(res.message)
                                                        }
                                                        OrbitScopedOutcome.Stale -> Unit
                                                    }
                                                } finally {
                                                    refreshingModelsNow = false
                                                }
                                            }
                                        },
                                        enabled = !harnessBusy,
                                        containerColor = colors.elevated,
                                        borderColor = colors.hairline,
                                        minVisualHeight = 32.dp,
                                        horizontalPadding = 10.dp,
                                        verticalPadding = 6.dp,
                                    ) {
                                        if (refreshingModelsNow) {
                                            CircularProgressIndicator(
                                                modifier = Modifier.size(13.dp),
                                                strokeWidth = 1.8.dp,
                                                color = colors.primary,
                                            )
                                        } else {
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.RotateCw,
                                                contentDescription = null,
                                                tint = colors.primary,
                                                size = 13.dp,
                                            )
                                        }
                                        Text(
                                            text = stringResource(
                                                if (refreshingModelsNow) R.string.w2_settings_agents_refreshing_models
                                                else R.string.w2_settings_agents_refresh_models,
                                            ),
                                            style = typography.metaMedium,
                                            color = colors.primary,
                                        )
                                    }

                                    if (hasUpdatableCli) {
                                        OrbitCompactActionPill(
                                            onClick = {
                                                val activeStore = store ?: return@OrbitCompactActionPill
                                                if (harnessBusy) return@OrbitCompactActionPill
                                                updatingAllClis = true
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                scope.launch {
                                                    try {
                                                        when (val res = activeStore.updateCliHarnesses(
                                                            hostId = hostId,
                                                            harnessIds = emptyList(),
                                                            includeAcp = true,
                                                            refreshModels = true,
                                                        )) {
                                                            is OrbitScopedOutcome.Success -> {
                                                                val report = res.value
                                                                haptics.perform(
                                                                    if (report.failedCount > 0) OrbitHapticTier.WARNING
                                                                    else OrbitHapticTier.SUCCESS,
                                                                )
                                                                onShowToast(
                                                                    if (report.failedCount > 0) {
                                                                        context.getString(
                                                                            R.string.w2_settings_agents_cli_update_failed_summary,
                                                                            report.upgradedCount,
                                                                            report.upToDateCount,
                                                                            report.failedCount,
                                                                        )
                                                                    } else {
                                                                        context.getString(
                                                                            R.string.w2_settings_agents_cli_update_ok_summary,
                                                                            report.upgradedCount,
                                                                            report.upToDateCount,
                                                                        )
                                                                    },
                                                                )
                                                                loadPageData(forceRefresh = false)
                                                            }
                                                            is OrbitScopedOutcome.Failure -> {
                                                                haptics.perform(OrbitHapticTier.WARNING)
                                                                onShowToast(res.message)
                                                            }
                                                            OrbitScopedOutcome.Stale -> Unit
                                                        }
                                                    } finally {
                                                        updatingAllClis = false
                                                    }
                                                }
                                            },
                                            enabled = !harnessBusy,
                                            containerColor = colors.elevated,
                                            borderColor = colors.hairline,
                                            minVisualHeight = 32.dp,
                                            horizontalPadding = 10.dp,
                                            verticalPadding = 6.dp,
                                        ) {
                                            if (updatingAllClis) {
                                                CircularProgressIndicator(
                                                    modifier = Modifier.size(13.dp),
                                                    strokeWidth = 1.8.dp,
                                                    color = colors.primary,
                                                )
                                            } else {
                                                OrbitLucideIcon(
                                                    iconRes = OrbitLucideIcons.ArrowUp,
                                                    contentDescription = null,
                                                    tint = colors.primary,
                                                    size = 13.dp,
                                                )
                                            }
                                            Text(
                                                text = stringResource(
                                                    if (updatingAllClis) R.string.w2_settings_agents_updating_clis
                                                    else R.string.w2_settings_agents_update_all_clis,
                                                ),
                                                style = typography.metaMedium,
                                                color = colors.primary,
                                            )
                                        }
                                    }
                                }
                                OrbitGroupedInsetCard(modifier = Modifier.selectableGroup()) {
                                    displayedCatalogs.forEachIndexed { idx, cat ->
                                        val isInstalled = installedProviderKinds.isEmpty() ||
                                            cat.provider in installedProviderKinds
                                        val isCurrentProvider = cat.provider == currentProvider
                                        val slug = store?.wireProviderSlug(cat.provider).orEmpty()
                                        val harness = harnessByProvider[slug]
                                        val rowUpdating = updatingAllClis || updatingHarnessId == slug
                                        val modelCountText = stringResource(
                                            R.string.w2_settings_agents_models_count,
                                            cat.models.size,
                                        )
                                        val subtitle = if (!harness?.installedVersion.isNullOrBlank()) {
                                            "v${harness?.installedVersion} · $modelCountText"
                                        } else {
                                            modelCountText
                                        }
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = 52.dp)
                                                .selectable(
                                                    selected = isCurrentProvider,
                                                    role = Role.RadioButton,
                                                    onClick = {
                                                        haptics.perform(OrbitHapticTier.SELECTION)
                                                        store?.switchDraftProvider(cat.provider)
                                                    },
                                                )
                                                .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                                        ) {
                                            OrbitProviderIcon(provider = cat.provider, size = 18.dp)
                                            Column(
                                                modifier = Modifier.weight(1f),
                                                verticalArrangement = Arrangement.spacedBy(2.dp),
                                            ) {
                                                Text(
                                                    text = OrbitFormatters.providerLabel(cat.provider),
                                                    style = typography.subheadMedium,
                                                    color = if (isInstalled) colors.fgPrimary else colors.fgTertiary,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                                Text(
                                                    text = subtitle,
                                                    style = typography.meta,
                                                    color = colors.fgTertiary,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                            if (harness != null && harness.installed && harness.canUpdate) {
                                                OrbitCompactActionPill(
                                                    onClick = {
                                                        val activeStore = store ?: return@OrbitCompactActionPill
                                                        if (harnessBusy) return@OrbitCompactActionPill
                                                        updatingHarnessId = harness.harnessId
                                                        haptics.perform(OrbitHapticTier.ACTION)
                                                        scope.launch {
                                                            try {
                                                                when (val res = activeStore.updateCliHarnesses(
                                                                    hostId = hostId,
                                                                    harnessIds = listOf(harness.harnessId),
                                                                    includeAcp = false,
                                                                    refreshModels = true,
                                                                )) {
                                                                    is OrbitScopedOutcome.Success -> {
                                                                        val report = res.value
                                                                        haptics.perform(
                                                                            if (report.failedCount > 0) OrbitHapticTier.WARNING
                                                                            else OrbitHapticTier.SUCCESS,
                                                                        )
                                                                        val item = report.results.firstOrNull()
                                                                        onShowToast(
                                                                            item?.error
                                                                                ?: item?.summary
                                                                                ?: context.getString(
                                                                                    R.string.w2_settings_agents_cli_update_ok_summary,
                                                                                    report.upgradedCount,
                                                                                    report.upToDateCount,
                                                                                ),
                                                                        )
                                                                        loadPageData(forceRefresh = false)
                                                                    }
                                                                    is OrbitScopedOutcome.Failure -> {
                                                                        haptics.perform(OrbitHapticTier.WARNING)
                                                                        onShowToast(res.message)
                                                                    }
                                                                    OrbitScopedOutcome.Stale -> Unit
                                                                }
                                                            } finally {
                                                                updatingHarnessId = null
                                                            }
                                                        }
                                                    },
                                                    enabled = !harnessBusy,
                                                    containerColor = colors.subtleFill,
                                                    minVisualHeight = 28.dp,
                                                    horizontalPadding = 10.dp,
                                                    verticalPadding = 4.dp,
                                                ) {
                                                    if (rowUpdating) {
                                                        CircularProgressIndicator(
                                                            modifier = Modifier.size(12.dp),
                                                            strokeWidth = 1.6.dp,
                                                            color = colors.primary,
                                                        )
                                                    } else {
                                                        Text(
                                                            text = stringResource(R.string.w2_settings_agents_update_cli),
                                                            style = typography.metaMedium,
                                                            color = colors.primary,
                                                        )
                                                    }
                                                }
                                            }
                                            if (isCurrentProvider) {
                                                OrbitLucideIcon(
                                                    iconRes = OrbitLucideIcons.Check,
                                                    contentDescription = null,
                                                    tint = colors.primary,
                                                    size = 15.dp,
                                                )
                                            }
                                        }
                                        if (idx < displayedCatalogs.lastIndex) {
                                            OrbitSettingsInsetDivider(startPaddingDp = 46)
                                        }
                                    }
                                }
                            }
                        }

                        // 2b. Recommended Sub-Agent Task Routing (one-click pull latest)
                        item(key = "agents_task_routing") {
                            val src = routingSnapshot?.recommendedSource
                            val revText = when {
                                src == null -> stringResource(R.string.w2_settings_routing_recommended_desc)
                                src.source == "remote" -> stringResource(
                                    R.string.w2_settings_routing_source_remote,
                                    src.revision,
                                )
                                else -> stringResource(
                                    R.string.w2_settings_routing_source_builtin,
                                    src.revision,
                                )
                            }
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_settings_routing_section),
                                    modifier = Modifier.semantics { heading() },
                                )
                                OrbitGroupedInsetCard {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        Column(
                                            modifier = Modifier.weight(1f),
                                            verticalArrangement = Arrangement.spacedBy(2.dp),
                                        ) {
                                            Text(
                                                text = stringResource(R.string.w2_settings_routing_recommended_title),
                                                style = typography.subheadMedium,
                                                color = colors.fgPrimary,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                            Text(
                                                text = revText,
                                                style = typography.code,
                                                color = colors.fgTertiary,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }
                                        OrbitCompactActionPill(
                                            onClick = {
                                                val activeStore = store ?: return@OrbitCompactActionPill
                                                if (pullingRecommended) return@OrbitCompactActionPill
                                                pullingRecommended = true
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                scope.launch {
                                                    try {
                                                        when (val res = activeStore.refreshRecommendedTaskRouting(
                                                            hostId = hostId,
                                                            sourceUrl = null,
                                                            resetCustomOverrides = false,
                                                        )) {
                                                            is OrbitScopedOutcome.Success -> {
                                                                routingSnapshot = res.value
                                                                haptics.perform(OrbitHapticTier.SUCCESS)
                                                                onShowToast(
                                                                    context.getString(
                                                                        R.string.w2_settings_routing_pull_ok,
                                                                        res.value.recommendedSource?.revision ?: "latest",
                                                                    ),
                                                                )
                                                            }
                                                            is OrbitScopedOutcome.Failure -> {
                                                                haptics.perform(OrbitHapticTier.WARNING)
                                                                onShowToast(res.message)
                                                            }
                                                            OrbitScopedOutcome.Stale -> Unit
                                                        }
                                                    } finally {
                                                        pullingRecommended = false
                                                    }
                                                }
                                            },
                                            enabled = !pullingRecommended,
                                            containerColor = colors.subtleFill,
                                            minVisualHeight = 32.dp,
                                            horizontalPadding = 10.dp,
                                            verticalPadding = 6.dp,
                                        ) {
                                            if (pullingRecommended) {
                                                CircularProgressIndicator(
                                                    modifier = Modifier.size(13.dp),
                                                    strokeWidth = 1.8.dp,
                                                    color = colors.primary,
                                                )
                                            } else {
                                                OrbitLucideIcon(
                                                    iconRes = OrbitLucideIcons.Download,
                                                    contentDescription = null,
                                                    tint = colors.primary,
                                                    size = 13.dp,
                                                )
                                            }
                                            Text(
                                                text = stringResource(
                                                    if (pullingRecommended) R.string.w2_settings_routing_pulling
                                                    else R.string.w2_settings_routing_pull_latest,
                                                ),
                                                style = typography.metaMedium,
                                                color = colors.primary,
                                            )
                                        }
                                    }
                                    val previewRoutes = routingSnapshot?.effectiveRoutes.orEmpty().take(4)
                                    previewRoutes.forEach { route ->
                                        OrbitSettingsCardDivider()
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .padding(horizontal = OrbitSpacing.lg, vertical = 9.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            Text(
                                                text = route.roleLabel,
                                                style = typography.metaMedium,
                                                color = colors.fgPrimary,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                            Spacer(modifier = Modifier.weight(1f))
                                            Text(
                                                text = listOfNotNull(
                                                    route.resolvedProvider,
                                                    route.resolvedModel,
                                                    route.effort,
                                                ).joinToString(" · "),
                                                style = typography.code,
                                                color = colors.fgTertiary,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }
                                    }
                                }
                            }
                        }

                        // 3. ACP Registry (Auto-load + Pull-to-Refresh + Modal Create + Toast Test + CLI Update)
                        item(key = "agents_acp_registry") {
                            val acpHarnessById = remember(cliHarnesses) {
                                cliHarnesses.mapNotNull { h -> h.acpAgentId?.let { it to h } }.toMap()
                            }
                            val acpUpdateBusy = refreshingModelsNow || updatingAllClis || updatingHarnessId != null
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_settings_acp_section),
                                    modifier = Modifier.semantics { heading() },
                                    trailing = {
                                        OrbitCompactActionPill(
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                customAcpError = null
                                                showCreateAcpSheet = true
                                            },
                                            containerColor = colors.elevated,
                                            borderColor = colors.hairline,
                                            minVisualHeight = 32.dp,
                                            horizontalPadding = 10.dp,
                                            verticalPadding = 6.dp,
                                        ) {
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.Plus,
                                                contentDescription = null,
                                                tint = colors.primary,
                                                size = 13.dp,
                                            )
                                            Text(
                                                text = stringResource(R.string.w2_settings_acp_add_custom),
                                                style = typography.metaSemiBold,
                                                color = colors.primary,
                                            )
                                        }
                                    },
                                )

                                acpError?.let { err ->
                                    OrbitSettingsMessageCard(text = err, isError = true)
                                }

                                if (loadingAcp && acpAgents.isEmpty()) {
                                    OrbitSettingsLoadingCard()
                                } else if (acpAgents.isEmpty()) {
                                    OrbitSettingsMessageCard(
                                        text = stringResource(R.string.w2_settings_acp_empty),
                                    )
                                } else {
                                    OrbitGroupedInsetCard {
                                        acpAgents.forEachIndexed { idx, avail ->
                                            val isTesting = testingAgentId == avail.spec.id
                                            val isCustom = avail.spec.source == FfiAcpAgentSource.CUSTOM
                                            val acpHarness = acpHarnessById[avail.spec.id]
                                            val isUpdatingAcp = acpHarness != null &&
                                                (updatingAllClis || updatingHarnessId == acpHarness.harnessId)
                                            Row(
                                                modifier = Modifier
                                                    .fillMaxWidth()
                                                    .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                                                verticalAlignment = Alignment.CenterVertically,
                                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                            ) {
                                                Column(
                                                    modifier = Modifier.weight(1f),
                                                    verticalArrangement = Arrangement.spacedBy(3.dp),
                                                ) {
                                                    Row(
                                                        verticalAlignment = Alignment.CenterVertically,
                                                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                                                    ) {
                                                        Text(
                                                            text = avail.spec.name,
                                                            style = typography.subheadMedium,
                                                            color = colors.fgPrimary,
                                                            maxLines = 1,
                                                            overflow = TextOverflow.Ellipsis,
                                                            modifier = Modifier.weight(1f, fill = false),
                                                        )
                                                        OrbitSettingsBadgePill(
                                                            label = stringResource(
                                                                if (avail.installed) {
                                                                    R.string.w2_settings_acp_installed
                                                                } else {
                                                                    R.string.w2_settings_acp_not_installed
                                                                }
                                                            ),
                                                            color = if (avail.installed) {
                                                                colors.directAdded
                                                            } else {
                                                                colors.fgTertiary
                                                            },
                                                        )
                                                    }
                                                    Text(
                                                        text = buildString {
                                                            append(avail.spec.command)
                                                            if (avail.spec.args.isNotEmpty()) {
                                                                append(' ')
                                                                append(avail.spec.args.joinToString(" "))
                                                            }
                                                        },
                                                        style = typography.code,
                                                        color = colors.fgTertiary,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis,
                                                    )
                                                }

                                                if (acpHarness != null && acpHarness.installed && acpHarness.canUpdate) {
                                                    OrbitCompactActionPill(
                                                        onClick = {
                                                            val activeStore = store ?: return@OrbitCompactActionPill
                                                            if (acpUpdateBusy) return@OrbitCompactActionPill
                                                            updatingHarnessId = acpHarness.harnessId
                                                            haptics.perform(OrbitHapticTier.ACTION)
                                                            scope.launch {
                                                                try {
                                                                    when (val res = activeStore.updateCliHarnesses(
                                                                        hostId = hostId,
                                                                        harnessIds = listOf(acpHarness.harnessId),
                                                                        includeAcp = true,
                                                                        refreshModels = true,
                                                                    )) {
                                                                        is OrbitScopedOutcome.Success -> {
                                                                            val report = res.value
                                                                            haptics.perform(
                                                                                if (report.failedCount > 0) OrbitHapticTier.WARNING
                                                                                else OrbitHapticTier.SUCCESS,
                                                                            )
                                                                            val item = report.results.firstOrNull()
                                                                            onShowToast(
                                                                                item?.error
                                                                                    ?: item?.summary
                                                                                    ?: context.getString(
                                                                                        R.string.w2_settings_agents_cli_update_ok_summary,
                                                                                        report.upgradedCount,
                                                                                        report.upToDateCount,
                                                                                    ),
                                                                            )
                                                                            loadPageData(forceRefresh = false)
                                                                        }
                                                                        is OrbitScopedOutcome.Failure -> {
                                                                            haptics.perform(OrbitHapticTier.WARNING)
                                                                            onShowToast(res.message)
                                                                        }
                                                                        OrbitScopedOutcome.Stale -> Unit
                                                                    }
                                                                } finally {
                                                                    if (updatingHarnessId == acpHarness.harnessId) {
                                                                        updatingHarnessId = null
                                                                    }
                                                                }
                                                            }
                                                        },
                                                        enabled = !acpUpdateBusy && store != null,
                                                        containerColor = colors.subtleFill,
                                                        minVisualHeight = 32.dp,
                                                        horizontalPadding = 10.dp,
                                                        verticalPadding = 6.dp,
                                                    ) {
                                                        if (isUpdatingAcp) {
                                                            CircularProgressIndicator(
                                                                modifier = Modifier.size(12.dp),
                                                                strokeWidth = 1.6.dp,
                                                                color = colors.primary,
                                                            )
                                                        } else {
                                                            Text(
                                                                text = stringResource(R.string.w2_settings_agents_update_cli),
                                                                style = typography.metaSemiBold,
                                                                color = colors.primary,
                                                            )
                                                        }
                                                    }
                                                }

                                                // Test CTA -> non-blocking Toast (H-56)
                                                OrbitCompactActionPill(
                                                    onClick = {
                                                        val activeStore = store ?: return@OrbitCompactActionPill
                                                        testingAgentId = avail.spec.id
                                                        haptics.perform(OrbitHapticTier.ACTION)
                                                        scope.launch {
                                                            try {
                                                                val res = activeStore.runScopedCoreRpc(
                                                                    hostId = hostId,
                                                                    fallbackError = "ACP probe failed",
                                                                ) { activeCore, hid ->
                                                                    activeCore.testAcpAgent(hid, avail.spec.id, null)
                                                                }
                                                                when (res) {
                                                                    is OrbitScopedOutcome.Success -> {
                                                                        val probe = res.value
                                                                        if (probe.ok) {
                                                                            haptics.perform(OrbitHapticTier.SUCCESS)
                                                                            onShowToast(
                                                                                context.getString(
                                                                                    R.string.w2_settings_acp_test_ok,
                                                                                    probe.agentId,
                                                                                    probe.latencyMs.toLong(),
                                                                                )
                                                                            )
                                                                        } else {
                                                                            haptics.perform(OrbitHapticTier.WARNING)
                                                                            val detail = probe.error?.trim().orEmpty()
                                                                            onShowToast(
                                                                                if (detail.isNotEmpty()) {
                                                                                    context.getString(
                                                                                        R.string.w2_settings_acp_test_failed_detail,
                                                                                        probe.agentId,
                                                                                        detail,
                                                                                    )
                                                                                } else {
                                                                                    context.getString(
                                                                                        R.string.w2_settings_acp_test_failed,
                                                                                        probe.agentId,
                                                                                    )
                                                                                }
                                                                            )
                                                                        }
                                                                    }
                                                                    is OrbitScopedOutcome.Failure -> {
                                                                        haptics.perform(OrbitHapticTier.WARNING)
                                                                        onShowToast(
                                                                            context.getString(
                                                                                R.string.w2_settings_acp_test_failed_detail,
                                                                                avail.spec.id,
                                                                                res.message,
                                                                            )
                                                                        )
                                                                    }
                                                                    OrbitScopedOutcome.Stale -> Unit
                                                                }
                                                            } finally {
                                                                if (testingAgentId == avail.spec.id) {
                                                                    testingAgentId = null
                                                                }
                                                            }
                                                        }
                                                    },
                                                    enabled = testingAgentId == null && store != null,
                                                    containerColor = colors.subtleFill,
                                                    minVisualHeight = 32.dp,
                                                    horizontalPadding = 10.dp,
                                                    verticalPadding = 6.dp,
                                                ) {
                                                    Text(
                                                        text = stringResource(
                                                            if (isTesting) {
                                                                R.string.w2_settings_acp_testing
                                                            } else {
                                                                R.string.w2_settings_acp_test
                                                            }
                                                        ),
                                                        style = typography.metaSemiBold,
                                                        color = if (testingAgentId == null && store != null) {
                                                            colors.primary
                                                        } else {
                                                            colors.fgTertiary
                                                        },
                                                    )
                                                }

                                                if (isCustom) {
                                                    IconButton(
                                                        onClick = {
                                                            haptics.perform(OrbitHapticTier.WARNING)
                                                            confirmDeleteAcp = avail
                                                        },
                                                    ) {
                                                        OrbitLucideIcon(
                                                            iconRes = OrbitLucideIcons.Trash2,
                                                            contentDescription = stringResource(
                                                                R.string.w2_settings_action_delete
                                                            ),
                                                            tint = colors.dangerRemoved,
                                                            size = 15.dp,
                                                        )
                                                    }
                                                }
                                            }
                                            if (idx < acpAgents.lastIndex) {
                                                OrbitSettingsCardDivider()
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
    }
}

// ---------------------------------------------------------------------------
// Group 3 · Agents & Safety: Permissions & Guardian (H-51, H-55 — NO duplicate Default Mode!)
// ---------------------------------------------------------------------------

private fun defaultPatternKindForTool(toolKind: PermissionRuleToolKind): PermissionRulePatternKind =
    when (toolKind) {
        PermissionRuleToolKind.SHELL -> PermissionRulePatternKind.COMMAND_PREFIX
        PermissionRuleToolKind.FILE_WRITE, PermissionRuleToolKind.FILE_READ -> PermissionRulePatternKind.PATH_GLOB
        else -> PermissionRulePatternKind.TOOL_NAME
    }

@StringRes
private fun permissionRuleToolLabelRes(toolKind: PermissionRuleToolKind): Int = when (toolKind) {
    PermissionRuleToolKind.SHELL -> R.string.w2_settings_rule_tool_shell
    PermissionRuleToolKind.FILE_WRITE -> R.string.w2_settings_rule_tool_file_write
    PermissionRuleToolKind.FILE_READ -> R.string.w2_settings_rule_tool_file_read
    PermissionRuleToolKind.MCP_TOOL -> R.string.w2_settings_rule_tool_mcp
    PermissionRuleToolKind.NETWORK -> R.string.w2_settings_rule_tool_network
    PermissionRuleToolKind.ANY -> R.string.w2_settings_rule_tool_any
}

@StringRes
private fun permissionRuleScopeLabelRes(scopeKind: PermissionRuleScopeKind): Int = when (scopeKind) {
    PermissionRuleScopeKind.HOST -> R.string.w2_settings_rule_scope_host
    PermissionRuleScopeKind.PROJECT -> R.string.w2_settings_rule_scope_project
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SettingsPermissionsGuardianSubpage(
    store: OrbitAndroidStore?,
    liveUi: OrbitUiState?,
    hostId: String,
    rootEpoch: Int,
    onShowToast: (String) -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = rememberOrbitHaptics()
    val scope = rememberCoroutineScope()

    var guardianConfig by remember(hostId) {
        mutableStateOf(
            liveUi?.guardianSnapshot?.config?.takeIf { liveUi.selectedHostId == hostId }
        )
    }
    var rules by remember(hostId) {
        mutableStateOf(
            if (liveUi?.selectedHostId == hostId) liveUi.permissionRules else emptyList()
        )
    }
    var loading by remember(hostId) { mutableStateOf(false) }
    var savingGuardian by remember(hostId) { mutableStateOf(false) }
    var errorText by remember(hostId) { mutableStateOf<String?>(null) }

    var showNewRuleSheet by remember { mutableStateOf(false) }
    var newRuleDecision by remember { mutableStateOf(PermissionRuleDecision.ALLOW) }
    var newRuleScope by remember { mutableStateOf(PermissionRuleScopeKind.HOST) }
    var newRuleToolKind by remember { mutableStateOf(PermissionRuleToolKind.SHELL) }
    var newRulePattern by remember { mutableStateOf("") }
    var savingRule by remember { mutableStateOf(false) }
    var newRuleError by remember { mutableStateOf<String?>(null) }

    var confirmDeleteRule by remember { mutableStateOf<PermissionRuleRecord?>(null) }
    var requestSeq by remember(hostId, rootEpoch) { mutableIntStateOf(0) }

    val hostActiveCwd = remember(
        liveUi?.selectedHostId,
        liveUi?.activeCwd,
        liveUi?.projects,
        liveUi?.hostDetail,
        hostId,
    ) {
        collectHostScopedCwds(liveUi, hostId).firstOrNull()
    }

    suspend fun loadAll() {
        if (store == null || hostId.isBlank()) return
        requestSeq += 1
        val mySeq = requestSeq
        loading = true
        errorText = null
        try {
            val gOutcome = store.runScopedCoreRpc(
                hostId = hostId,
                fallbackError = "Failed to load Guardian policy",
            ) { activeCore, hid ->
                activeCore.getGuardianConfig(hid)
            }
            val rOutcome = store.runScopedCoreRpc(
                hostId = hostId,
                fallbackError = "Failed to load permission rules",
            ) { activeCore, hid ->
                activeCore.listPermissionRules(hid, hostActiveCwd)
            }
            if (mySeq != requestSeq) return
            when (gOutcome) {
                is OrbitScopedOutcome.Success -> guardianConfig = gOutcome.value.config
                is OrbitScopedOutcome.Failure -> errorText = gOutcome.message
                OrbitScopedOutcome.Stale -> return
            }
            when (rOutcome) {
                is OrbitScopedOutcome.Success -> rules = rOutcome.value
                is OrbitScopedOutcome.Failure -> if (errorText == null) errorText = rOutcome.message
                OrbitScopedOutcome.Stale -> return
            }
        } finally {
            if (mySeq == requestSeq) {
                loading = false
            }
        }
    }

    LaunchedEffect(hostId, rootEpoch, store) {
        if (hostId.isNotBlank()) {
            loadAll()
        }
    }

    fun saveGuardian(next: GuardianPolicyConfig) {
        if (store == null || hostId.isBlank() || savingGuardian) return
        val prev = guardianConfig
        guardianConfig = next
        requestSeq += 1
        val mySeq = requestSeq
        savingGuardian = true
        scope.launch {
            try {
                val outcome = store.runScopedCoreRpc(
                    hostId = hostId,
                    fallbackError = "Failed to update Guardian policy",
                ) { activeCore, hid ->
                    activeCore.updateGuardianConfig(hid, next)
                }
                when (outcome) {
                    is OrbitScopedOutcome.Success -> {
                        if (mySeq == requestSeq) {
                            guardianConfig = outcome.value.config
                        }
                        haptics.perform(OrbitHapticTier.SUCCESS)
                        store.refreshPermissionRulesAndGuardian()
                    }
                    is OrbitScopedOutcome.Failure -> {
                        if (mySeq == requestSeq) {
                            guardianConfig = prev
                        }
                        haptics.perform(OrbitHapticTier.WARNING)
                        onShowToast(outcome.message)
                    }
                    OrbitScopedOutcome.Stale -> Unit
                }
            } finally {
                savingGuardian = false
            }
        }
    }

    confirmDeleteRule?.let { target ->
        AlertDialog(
            onDismissRequest = { confirmDeleteRule = null },
            containerColor = colors.elevated,
            titleContentColor = colors.fgPrimary,
            textContentColor = colors.fgSecondary,
            title = {
                Text(
                    text = stringResource(R.string.w2_settings_rule_delete_title),
                    style = typography.title,
                )
            },
            text = {
                Text(
                    text = stringResource(R.string.w2_settings_rule_delete_msg, target.pattern),
                    style = typography.subhead,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        val ruleId = target.id
                        confirmDeleteRule = null
                        if (store != null && hostId.isNotBlank()) {
                            scope.launch {
                                val res = store.runScopedCoreRpc(
                                    hostId = hostId,
                                    fallbackError = "Failed to delete rule",
                                ) { activeCore, hid ->
                                    activeCore.deletePermissionRule(hid, ruleId)
                                }
                                when (res) {
                                    is OrbitScopedOutcome.Success -> {
                                        requestSeq += 1
                                        rules = rules.filterNot { it.id == ruleId }
                                        haptics.perform(OrbitHapticTier.WARNING)
                                        onShowToast(context.getString(R.string.w2_settings_rule_deleted_toast))
                                        store.refreshPermissionRulesAndGuardian()
                                    }
                                    is OrbitScopedOutcome.Failure -> {
                                        haptics.perform(OrbitHapticTier.WARNING)
                                        onShowToast(res.message)
                                    }
                                    OrbitScopedOutcome.Stale -> Unit
                                }
                            }
                        }
                    },
                ) {
                    Text(
                        text = stringResource(R.string.w2_settings_action_delete),
                        color = colors.dangerRemoved,
                        style = typography.subheadSemiBold,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmDeleteRule = null }) {
                    Text(
                        text = stringResource(R.string.w2_settings_action_cancel),
                        color = colors.fgSecondary,
                        style = typography.subheadMedium,
                    )
                }
            },
        )
    }

    // Modal sheet for New Permission Rule
    if (showNewRuleSheet) {
        val modalState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
        val toolKinds = remember {
            listOf(
                PermissionRuleToolKind.SHELL to R.string.w2_settings_rule_tool_shell,
                PermissionRuleToolKind.FILE_WRITE to R.string.w2_settings_rule_tool_file_write,
                PermissionRuleToolKind.FILE_READ to R.string.w2_settings_rule_tool_file_read,
                PermissionRuleToolKind.MCP_TOOL to R.string.w2_settings_rule_tool_mcp,
                PermissionRuleToolKind.NETWORK to R.string.w2_settings_rule_tool_network,
                PermissionRuleToolKind.ANY to R.string.w2_settings_rule_tool_any,
            )
        }
        val patternPlaceholder = when (defaultPatternKindForTool(newRuleToolKind)) {
            PermissionRulePatternKind.PATH_GLOB -> stringResource(R.string.w2_settings_rule_pattern_path_ph)
            PermissionRulePatternKind.TOOL_NAME -> stringResource(R.string.w2_settings_rule_pattern_tool_ph)
            else -> stringResource(R.string.w2_settings_rule_pattern_shell_ph)
        }

        ModalBottomSheet(
            onDismissRequest = { if (!savingRule) showNewRuleSheet = false },
            sheetState = modalState,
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
                ) {
                    Text(
                        text = stringResource(R.string.w2_settings_rules_new),
                        style = typography.title,
                        color = colors.fgPrimary,
                        modifier = Modifier
                            .weight(1f)
                            .semantics { heading() },
                    )
                    IconButton(
                        onClick = { showNewRuleSheet = false },
                        enabled = !savingRule,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.X,
                            contentDescription = stringResource(R.string.w2_settings_close),
                            tint = colors.fgSecondary,
                            size = 18.dp,
                        )
                    }
                }

                newRuleError?.let { err ->
                    OrbitSettingsMessageCard(text = err, isError = true)
                }

                OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.lg)) {
                    Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md)) {
                        // Decision
                        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(
                                text = stringResource(R.string.w2_settings_rule_decision_label),
                                style = typography.metaMedium,
                                color = colors.fgSecondary,
                            )
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .selectableGroup(),
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                listOf(
                                    PermissionRuleDecision.ALLOW to R.string.w2_settings_rule_allow,
                                    PermissionRuleDecision.DENY to R.string.w2_settings_rule_deny,
                                ).forEach { (dec, labelRes) ->
                                    val selected = newRuleDecision == dec
                                    OrbitCompactActionPill(
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            newRuleDecision = dec
                                        },
                                        selected = selected,
                                        role = Role.RadioButton,
                                        containerColor = if (selected) colors.primary else colors.subtleFill,
                                        fillMaxWidth = true,
                                        minVisualHeight = 38.dp,
                                        horizontalPadding = 12.dp,
                                        verticalPadding = 6.dp,
                                        modifier = Modifier.weight(1f),
                                    ) {
                                        Text(
                                            text = stringResource(labelRes),
                                            style = typography.metaSemiBold,
                                            color = if (selected) colors.onPrimary else colors.fgSecondary,
                                        )
                                    }
                                }
                            }
                        }

                        // Scope
                        if (!hostActiveCwd.isNullOrBlank()) {
                            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Text(
                                    text = stringResource(R.string.w2_settings_rule_scope_label),
                                    style = typography.metaMedium,
                                    color = colors.fgSecondary,
                                )
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .selectableGroup(),
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    listOf(
                                        PermissionRuleScopeKind.HOST to R.string.w2_settings_rule_scope_host,
                                        PermissionRuleScopeKind.PROJECT to R.string.w2_settings_rule_scope_project,
                                    ).forEach { (sc, labelRes) ->
                                        val selected = newRuleScope == sc
                                        OrbitCompactActionPill(
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                newRuleScope = sc
                                            },
                                            selected = selected,
                                            role = Role.RadioButton,
                                            containerColor = if (selected) colors.primary else colors.subtleFill,
                                            fillMaxWidth = true,
                                            minVisualHeight = 38.dp,
                                            horizontalPadding = 12.dp,
                                            verticalPadding = 6.dp,
                                            modifier = Modifier.weight(1f),
                                        ) {
                                            Text(
                                                text = stringResource(labelRes),
                                                style = typography.metaSemiBold,
                                                color = if (selected) colors.onPrimary else colors.fgSecondary,
                                            )
                                        }
                                    }
                                }
                            }
                        }

                        // Tool Kind
                        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(
                                text = stringResource(R.string.w2_settings_rule_tool_label),
                                style = typography.metaMedium,
                                color = colors.fgSecondary,
                            )
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .selectableGroup()
                                    .horizontalScroll(rememberScrollState()),
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                toolKinds.forEach { (kind, labelRes) ->
                                    val selected = newRuleToolKind == kind
                                    OrbitCompactActionPill(
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            newRuleToolKind = kind
                                        },
                                        selected = selected,
                                        role = Role.RadioButton,
                                        containerColor = if (selected) colors.primary else colors.subtleFill,
                                        minVisualHeight = 34.dp,
                                        horizontalPadding = 12.dp,
                                        verticalPadding = 6.dp,
                                    ) {
                                        Text(
                                            text = stringResource(labelRes),
                                            style = typography.metaMedium,
                                            color = if (selected) colors.onPrimary else colors.fgSecondary,
                                        )
                                    }
                                }
                            }
                        }

                        // Pattern
                        val patternLabel = stringResource(R.string.w2_settings_rule_pattern_label)
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                            Text(
                                text = patternLabel,
                                style = typography.metaMedium,
                                color = colors.fgSecondary,
                            )
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = 42.dp)
                                    .clip(RoundedCornerShape(10.dp))
                                    .background(colors.subtleFill)
                                    .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                contentAlignment = Alignment.CenterStart,
                            ) {
                                if (newRulePattern.isEmpty()) {
                                    Text(
                                        text = patternPlaceholder,
                                        style = typography.code,
                                        color = colors.fgTertiary,
                                    )
                                }
                                BasicTextField(
                                    value = newRulePattern,
                                    onValueChange = { newRulePattern = it },
                                    singleLine = true,
                                    textStyle = typography.code.copy(color = colors.fgPrimary),
                                    cursorBrush = SolidColor(colors.primary),
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .semantics { contentDescription = patternLabel },
                                )
                            }
                        }
                    }
                }

                val canSave = newRulePattern.isNotBlank() && !savingRule && store != null && hostId.isNotBlank()
                Button(
                    onClick = {
                        val activeStore = store ?: return@Button
                        val effectiveScope = if (newRuleScope == PermissionRuleScopeKind.PROJECT &&
                            !hostActiveCwd.isNullOrBlank()
                        ) {
                            PermissionRuleScopeKind.PROJECT
                        } else {
                            PermissionRuleScopeKind.HOST
                        }
                        val input = UpsertPermissionRuleInput(
                            id = null,
                            scopeKind = effectiveScope,
                            projectCwd = if (effectiveScope == PermissionRuleScopeKind.PROJECT) {
                                hostActiveCwd
                            } else {
                                null
                            },
                            provider = null,
                            toolKind = newRuleToolKind,
                            patternKind = defaultPatternKindForTool(newRuleToolKind),
                            pattern = newRulePattern.trim(),
                            decision = newRuleDecision,
                            source = PermissionRuleSource.MANUAL,
                            note = null,
                        )
                        savingRule = true
                        newRuleError = null
                        scope.launch {
                            var savedOk = false
                            try {
                                val res = activeStore.runScopedCoreRpc(
                                    hostId = hostId,
                                    fallbackError = "Failed to save rule",
                                ) { activeCore, hid ->
                                    activeCore.upsertPermissionRule(hid, input)
                                }
                                when (res) {
                                    is OrbitScopedOutcome.Success -> {
                                        newRulePattern = ""
                                        newRuleError = null
                                        showNewRuleSheet = false
                                        haptics.perform(OrbitHapticTier.SUCCESS)
                                        onShowToast(context.getString(R.string.w2_settings_rule_saved_toast))
                                        savedOk = true
                                    }
                                    is OrbitScopedOutcome.Failure -> {
                                        newRuleError = res.message
                                        haptics.perform(OrbitHapticTier.WARNING)
                                    }
                                    OrbitScopedOutcome.Stale -> showNewRuleSheet = false
                                }
                            } finally {
                                savingRule = false
                            }
                            if (savedOk) {
                                loadAll()
                                activeStore.refreshPermissionRulesAndGuardian()
                            }
                        }
                    },
                    enabled = canSave,
                    shape = RoundedCornerShape(12.dp),
                    colors = orbitSettingsPrimaryButtonColors(colors),
                    elevation = null,
                    contentPadding = PaddingValues(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitSpacing.touchTarget),
                ) {
                    if (savingRule) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(16.dp),
                            strokeWidth = 2.dp,
                            color = colors.fgTertiary,
                        )
                    } else {
                        Text(
                            text = stringResource(R.string.w2_settings_action_save),
                            style = typography.subheadSemiBold,
                        )
                    }
                }
                Spacer(modifier = Modifier.height(OrbitSpacing.md))
            }
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas)
            .imePadding()
            .navigationBarsPadding(),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_item_permissions_guardian),
            onBack = onBack,
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "permissions_guardian::$hostId::$rootEpoch",
            onRefresh = { loadAll() },
            modifier = Modifier.weight(1f),
        ) {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.TopCenter,
            ) {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxSize()
                        .widthIn(max = 740.dp),
                    contentPadding = PaddingValues(
                        start = OrbitSpacing.lg,
                        end = OrbitSpacing.lg,
                        top = OrbitSpacing.xs,
                        bottom = OrbitSpacing.xl,
                    ),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.lg),
                ) {
                    if (hostId.isBlank()) {
                        item(key = "perm_no_host") {
                            OrbitSettingsMessageCard(
                                text = stringResource(R.string.w2_settings_no_host_selected),
                            )
                        }
                    } else {
                        errorText?.let { err ->
                            item(key = "perm_error") {
                                OrbitSettingsMessageCard(text = err, isError = true)
                            }
                        }

                        // 1. Guardian Policy (NO duplicate Default Permission Mode per H-55!)
                        item(key = "guardian_policy") {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_settings_guardian_section),
                                    modifier = Modifier.semantics { heading() },
                                )
                                val cfg = guardianConfig
                                if (loading && cfg == null) {
                                    OrbitSettingsLoadingCard()
                                } else if (cfg != null) {
                                    OrbitGroupedInsetCard {
                                        OrbitSettingsToggleRow(
                                            title = stringResource(R.string.w2_settings_guardian_enable),
                                            checked = cfg.enabled,
                                            enabled = !savingGuardian,
                                            onCheckedChange = { saveGuardian(cfg.copy(enabled = it)) },
                                        )
                                        if (cfg.enabled) {
                                            OrbitSettingsCardDivider()
                                            Row(
                                                modifier = Modifier
                                                    .fillMaxWidth()
                                                    .heightIn(min = OrbitSpacing.touchTarget)
                                                    .padding(horizontal = OrbitSpacing.lg, vertical = 4.dp),
                                                verticalAlignment = Alignment.CenterVertically,
                                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                            ) {
                                                Text(
                                                    text = stringResource(R.string.w2_settings_guardian_max_risk),
                                                    style = typography.subheadMedium,
                                                    color = colors.fgPrimary,
                                                    maxLines = 2,
                                                    overflow = TextOverflow.Ellipsis,
                                                    modifier = Modifier.weight(1f),
                                                )
                                                Row(
                                                    modifier = Modifier.selectableGroup(),
                                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                                    verticalAlignment = Alignment.CenterVertically,
                                                ) {
                                                    listOf(
                                                        GuardianRiskLevel.LOW to R.string.w2_settings_risk_low,
                                                        GuardianRiskLevel.MEDIUM to R.string.w2_settings_risk_medium,
                                                    ).forEach { (level, labelRes) ->
                                                        val selected = cfg.autoApproveMaxRisk == level
                                                        OrbitCompactActionPill(
                                                            onClick = {
                                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                                if (!selected) {
                                                                    saveGuardian(cfg.copy(autoApproveMaxRisk = level))
                                                                }
                                                            },
                                                            enabled = !savingGuardian,
                                                            selected = selected,
                                                            role = Role.RadioButton,
                                                            containerColor = if (selected) colors.primary else colors.subtleFill,
                                                            minVisualHeight = 32.dp,
                                                            horizontalPadding = 12.dp,
                                                            verticalPadding = 6.dp,
                                                        ) {
                                                            Text(
                                                                text = stringResource(labelRes),
                                                                style = typography.metaSemiBold,
                                                                color = if (selected) colors.onPrimary else colors.fgSecondary,
                                                            )
                                                        }
                                                    }
                                                }
                                            }
                                            OrbitSettingsCardDivider()
                                            OrbitSettingsToggleRow(
                                                title = stringResource(R.string.w2_settings_guardian_ai_medium),
                                                checked = cfg.useAiClassifierForMedium,
                                                enabled = !savingGuardian,
                                                onCheckedChange = {
                                                    saveGuardian(cfg.copy(useAiClassifierForMedium = it))
                                                },
                                            )
                                            OrbitSettingsCardDivider()
                                            OrbitSettingsToggleRow(
                                                title = stringResource(R.string.w2_settings_guardian_read_only),
                                                checked = cfg.allowReadOnlyTools,
                                                enabled = !savingGuardian,
                                                onCheckedChange = { saveGuardian(cfg.copy(allowReadOnlyTools = it)) },
                                            )
                                            OrbitSettingsCardDivider()
                                            OrbitSettingsToggleRow(
                                                title = stringResource(R.string.w2_settings_guardian_tests),
                                                checked = cfg.allowWorkspaceTests,
                                                enabled = !savingGuardian,
                                                onCheckedChange = { saveGuardian(cfg.copy(allowWorkspaceTests = it)) },
                                            )
                                            OrbitSettingsCardDivider()
                                            OrbitSettingsToggleRow(
                                                title = stringResource(R.string.w2_settings_guardian_tier2),
                                                checked = cfg.llmTier2Enabled,
                                                enabled = !savingGuardian,
                                                onCheckedChange = { saveGuardian(cfg.copy(llmTier2Enabled = it)) },
                                            )
                                        }
                                    }
                                }
                            }
                        }

                        // 2. Permission Rules
                        item(key = "permission_rules") {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_settings_rules_section),
                                    modifier = Modifier.semantics { heading() },
                                    trailing = {
                                        OrbitCompactActionPill(
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                newRuleError = null
                                                showNewRuleSheet = true
                                            },
                                            containerColor = colors.elevated,
                                            borderColor = colors.hairline,
                                            minVisualHeight = 32.dp,
                                            horizontalPadding = 10.dp,
                                            verticalPadding = 6.dp,
                                        ) {
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.Plus,
                                                contentDescription = null,
                                                tint = colors.primary,
                                                size = 13.dp,
                                            )
                                            Text(
                                                text = stringResource(R.string.w2_settings_rules_new),
                                                style = typography.metaSemiBold,
                                                color = colors.primary,
                                            )
                                        }
                                    },
                                )

                                if (rules.isEmpty()) {
                                    OrbitSettingsMessageCard(
                                        text = stringResource(R.string.w2_settings_rules_empty),
                                    )
                                } else {
                                    OrbitGroupedInsetCard {
                                        rules.forEachIndexed { idx, rule ->
                                            val isAllow = rule.decision == PermissionRuleDecision.ALLOW
                                            val toolLabel = stringResource(permissionRuleToolLabelRes(rule.toolKind))
                                            val scopeLabel = stringResource(permissionRuleScopeLabelRes(rule.scopeKind))
                                            Row(
                                                modifier = Modifier
                                                    .fillMaxWidth()
                                                    .heightIn(min = OrbitSpacing.touchTarget)
                                                    .padding(
                                                        start = OrbitSpacing.lg,
                                                        end = OrbitSpacing.xs,
                                                        top = 10.dp,
                                                        bottom = 10.dp,
                                                    ),
                                                verticalAlignment = Alignment.CenterVertically,
                                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                            ) {
                                                Column(
                                                    modifier = Modifier.weight(1f),
                                                    verticalArrangement = Arrangement.spacedBy(3.dp),
                                                ) {
                                                    Text(
                                                        text = rule.pattern,
                                                        style = typography.codeMedium,
                                                        color = colors.fgPrimary,
                                                        maxLines = 2,
                                                        overflow = TextOverflow.Ellipsis,
                                                    )
                                                    Text(
                                                        text = "$toolLabel · $scopeLabel · ${rule.matchCount}×",
                                                        style = typography.meta,
                                                        color = colors.fgTertiary,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis,
                                                    )
                                                }
                                                OrbitSettingsBadgePill(
                                                    label = stringResource(
                                                        if (isAllow) {
                                                            R.string.w2_settings_rule_allow
                                                        } else {
                                                            R.string.w2_settings_rule_deny
                                                        }
                                                    ),
                                                    color = if (isAllow) colors.directAdded else colors.dangerRemoved,
                                                )
                                                IconButton(
                                                    onClick = {
                                                        haptics.perform(OrbitHapticTier.WARNING)
                                                        confirmDeleteRule = rule
                                                    },
                                                ) {
                                                    OrbitLucideIcon(
                                                        iconRes = OrbitLucideIcons.Trash2,
                                                        contentDescription = stringResource(
                                                            R.string.w2_settings_action_delete
                                                        ),
                                                        tint = colors.dangerRemoved,
                                                        size = 15.dp,
                                                    )
                                                }
                                            }
                                            if (idx < rules.lastIndex) {
                                                OrbitSettingsCardDivider()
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
    }
}

// ---------------------------------------------------------------------------
// Group 3 · Agents & Safety: Usage & Quotas (fetchUsageInsights + Live Quotas + PTR)
// ---------------------------------------------------------------------------

private fun formatRawProviderSlug(raw: String): String =
    when (raw.trim().lowercase(Locale.ROOT)) {
        "claude_code", "claude" -> "Claude Code"
        "codex" -> "Codex"
        "antigravity", "agy" -> "Antigravity"
        "gemini_cli", "gemini" -> "Gemini CLI"
        "open_code", "opencode" -> "OpenCode"
        "cursor_agent", "cursor" -> "Cursor Agent"
        "copilot" -> "Copilot"
        "goose" -> "Goose"
        "pi" -> "Pi"
        "kimi" -> "Kimi"
        "cline" -> "Cline"
        "mistral_vibe" -> "Mistral Vibe"
        "augment" -> "Augment"
        "dsh" -> "DSH"
        "acp" -> "ACP"
        else -> raw.ifBlank { "Provider" }
    }

private const val DEFAULT_VISIBLE_BREAKDOWN_ROWS = 5

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SettingsUsageQuotasSubpage(
    store: OrbitAndroidStore?,
    liveUi: OrbitUiState?,
    hostId: String,
    rootEpoch: Int,
    fallbackQuotas: List<FfiProviderQuota>,
    onRefreshQuotasFallback: () -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()

    var selectedDays by remember(hostId) { mutableIntStateOf(7) }
    var breakdownKind by remember(hostId) { mutableStateOf(MobileUsageBreakdownKind.PROVIDER) }
    var breakdownExpanded by remember(hostId) { mutableStateOf(false) }
    var snapshot by remember(hostId) { mutableStateOf<FfiUsageInsightsSnapshot?>(null) }
    var hostQuotas by remember(hostId) {
        mutableStateOf(
            liveUi?.hostDetail?.takeIf { it.host.hostId == hostId }?.quotas ?: fallbackQuotas
        )
    }
    var loading by remember(hostId) { mutableStateOf(false) }
    var errorText by remember(hostId) { mutableStateOf<String?>(null) }
    var requestSeq by remember(hostId, rootEpoch) { mutableIntStateOf(0) }

    LaunchedEffect(liveUi?.hostDetail, hostId) {
        val current = liveUi?.hostDetail
        if (current != null && current.host.hostId == hostId) {
            hostQuotas = current.quotas
        }
    }

    suspend fun loadUsageAndQuotas() {
        if (hostId.isBlank()) return
        if (store == null) {
            onRefreshQuotasFallback()
            return
        }
        requestSeq += 1
        val mySeq = requestSeq
        val targetDays = selectedDays.toUInt()
        loading = true
        errorText = null
        try {
            val quotaOutcome = store.runScopedCoreRpc(hostId = hostId) { activeCore, hid ->
                runCatching { activeCore.refreshQuotas(hid) }
                activeCore.hostDetail(hid)?.quotas
            }
            if (mySeq == requestSeq && quotaOutcome is OrbitScopedOutcome.Success && quotaOutcome.value != null) {
                hostQuotas = quotaOutcome.value
            }

            val insightsOutcome = store.fetchUsageInsights(hostId = hostId, days = targetDays)
            if (mySeq == requestSeq) {
                when (insightsOutcome) {
                    is OrbitScopedOutcome.Success -> {
                        snapshot = insightsOutcome.value
                        errorText = null
                    }
                    is OrbitScopedOutcome.Failure -> {
                        errorText = insightsOutcome.message
                    }
                    OrbitScopedOutcome.Stale -> Unit
                }
            }
        } finally {
            if (mySeq == requestSeq) {
                loading = false
            }
        }
    }

    LaunchedEffect(hostId, selectedDays, rootEpoch, store) {
        if (hostId.isNotBlank()) {
            loadUsageAndQuotas()
        }
    }

    val periodOptions = remember {
        listOf(
            7 to R.string.w2_settings_usage_7d,
            30 to R.string.w2_settings_usage_30d,
        )
    }
    val breakdownOptions = remember {
        listOf(
            MobileUsageBreakdownKind.PROVIDER to R.string.w2_settings_usage_breakdown_provider,
            MobileUsageBreakdownKind.MODEL to R.string.w2_settings_usage_breakdown_model,
            MobileUsageBreakdownKind.PROJECT to R.string.w2_settings_usage_breakdown_project,
        )
    }

    val projectedQuotas = remember(hostQuotas, snapshot?.forecasts) {
        projectMobileQuotas(hostQuotas, snapshot?.forecasts.orEmpty())
    }
    val hasQuotas = projectedQuotas.active.isNotEmpty() || projectedQuotas.errors.isNotEmpty()
    val spendOverview = remember(snapshot, selectedDays) {
        buildMobileSpendOverview(snapshot, selectedDays)
    }
    val hasAnyBreakdownData = snapshot?.let { it.byModel.isNotEmpty() || it.byProject.isNotEmpty() } == true
    val allBreakdownRows = remember(snapshot, breakdownKind) {
        buildMobileBreakdownRows(
            snap = snapshot,
            view = breakdownKind,
            formatProviderName = ::formatRawProviderSlug,
            basenameOfPath = { raw ->
                val trimmed = raw.trimEnd('/', '\\')
                val slash = maxOf(trimmed.lastIndexOf('/'), trimmed.lastIndexOf('\\'))
                if (slash >= 0 && slash + 1 < trimmed.length) trimmed.substring(slash + 1) else trimmed
            },
        )
    }
    val visibleBreakdownRows = if (breakdownExpanded || allBreakdownRows.size <= DEFAULT_VISIBLE_BREAKDOWN_ROWS) {
        allBreakdownRows
    } else {
        allBreakdownRows.take(DEFAULT_VISIBLE_BREAKDOWN_ROWS)
    }
    val hiddenBreakdownCount = (allBreakdownRows.size - DEFAULT_VISIBLE_BREAKDOWN_ROWS).coerceAtLeast(0)

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas)
            .navigationBarsPadding(),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_item_usage_quotas),
            onBack = onBack,
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "usage_quotas::$hostId::$selectedDays::$rootEpoch",
            onRefresh = { loadUsageAndQuotas() },
            modifier = Modifier.weight(1f),
        ) {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.TopCenter,
            ) {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxSize()
                        .widthIn(max = 740.dp),
                    contentPadding = PaddingValues(
                        start = OrbitSpacing.lg,
                        end = OrbitSpacing.lg,
                        top = OrbitSpacing.xs,
                        bottom = OrbitSpacing.xl,
                    ),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.lg),
                ) {
                    if (hostId.isBlank()) {
                        item(key = "usage_no_host") {
                            OrbitSettingsMessageCard(
                                text = stringResource(R.string.w2_settings_no_host_selected),
                            )
                        }
                    } else {
                        // Section 1: Subscription Quotas (top priority, deterministic multi-account order)
                        if (hasQuotas) {
                            item(key = "usage_live_quotas") {
                                Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                                    OrbitGroupedSectionHeader(
                                        title = stringResource(R.string.w2_settings_usage_live_quotas),
                                        modifier = Modifier.semantics { heading() },
                                    )
                                    OrbitGroupedInsetCard {
                                        val totalBlocks = projectedQuotas.active.size + projectedQuotas.errors.size
                                        var blockIndex = 0
                                        projectedQuotas.active.forEach { quota ->
                                            ProjectedProviderQuotaBlock(quota = quota)
                                            blockIndex += 1
                                            if (blockIndex < totalBlocks) {
                                                OrbitSettingsCardDivider()
                                            }
                                        }
                                        projectedQuotas.errors.forEach { errQuota ->
                                            ProjectedQuotaErrorBlock(errQuota = errQuota)
                                            blockIndex += 1
                                            if (blockIndex < totalBlocks) {
                                                OrbitSettingsCardDivider()
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        // Section 2: Spend + 7D/30D period selector + Unified Breakdown
                        item(key = "usage_spend_section") {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_settings_usage_spend_section),
                                    modifier = Modifier.semantics { heading() },
                                )

                                SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                                    periodOptions.forEachIndexed { idx, (days, labelRes) ->
                                        val selected = selectedDays == days
                                        SegmentedButton(
                                            selected = selected,
                                            onClick = {
                                                if (!selected) {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    selectedDays = days
                                                    breakdownExpanded = false
                                                    snapshot = null
                                                }
                                            },
                                            shape = SegmentedButtonDefaults.itemShape(
                                                index = idx,
                                                count = periodOptions.size,
                                            ),
                                            colors = SegmentedButtonDefaults.colors(
                                                activeContainerColor = colors.primary,
                                                activeContentColor = colors.onPrimary,
                                                inactiveContainerColor = colors.elevated,
                                                inactiveContentColor = colors.fgSecondary,
                                                activeBorderColor = colors.hairline,
                                                inactiveBorderColor = colors.hairline,
                                            ),
                                            icon = {},
                                        ) {
                                            Text(
                                                text = stringResource(labelRes),
                                                style = if (selected) typography.subheadSemiBold else typography.subheadMedium,
                                                maxLines = 1,
                                                softWrap = false,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }
                                    }
                                }

                                if (loading && spendOverview == null) {
                                    OrbitSettingsLoadingCard()
                                } else if (errorText != null) {
                                    OrbitSettingsMessageCard(text = errorText.orEmpty(), isError = true)
                                } else if (spendOverview != null) {
                                    OrbitGroupedInsetCard {
                                        if (!spendOverview.hasActivity) {
                                            Box(
                                                modifier = Modifier
                                                    .fillMaxWidth()
                                                    .heightIn(min = OrbitSpacing.touchTarget)
                                                    .padding(OrbitSpacing.lg),
                                                contentAlignment = Alignment.CenterStart,
                                            ) {
                                                Text(
                                                    text = stringResource(R.string.w2_settings_usage_no_activity),
                                                    style = typography.subhead,
                                                    color = colors.fgTertiary,
                                                )
                                            }
                                        } else {
                                            Column(
                                                modifier = Modifier
                                                    .fillMaxWidth()
                                                    .padding(OrbitSpacing.lg),
                                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                            ) {
                                                Row(
                                                    modifier = Modifier.fillMaxWidth(),
                                                    verticalAlignment = Alignment.Bottom,
                                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                                ) {
                                                    Text(
                                                        text = spendOverview.totalCostText,
                                                        style = typography.title.copy(
                                                            fontFeatureSettings = "tnum",
                                                        ),
                                                        color = colors.fgPrimary,
                                                        maxLines = 1,
                                                    )
                                                    spendOverview.perActiveDayText?.let { perDay ->
                                                        Text(
                                                            text = stringResource(
                                                                R.string.w2_settings_usage_per_active_day,
                                                                perDay,
                                                            ),
                                                            style = typography.meta,
                                                            color = colors.fgTertiary,
                                                            maxLines = 1,
                                                        )
                                                    }
                                                }
                                                Row(
                                                    modifier = Modifier.fillMaxWidth(),
                                                    verticalAlignment = Alignment.CenterVertically,
                                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                                ) {
                                                    Text(
                                                        text = stringResource(
                                                            R.string.w2_settings_usage_tokens_turns_val,
                                                            spendOverview.totalTokensCompact,
                                                            spendOverview.totalTurns,
                                                        ),
                                                        style = typography.meta,
                                                        color = colors.fgTertiary,
                                                        maxLines = 1,
                                                    )
                                                    spendOverview.cacheSavingsText?.let { saved ->
                                                        Text(
                                                            text = "·",
                                                            style = typography.meta,
                                                            color = colors.fgTertiary,
                                                        )
                                                        Text(
                                                            text = stringResource(
                                                                R.string.w2_settings_usage_cache_saved_inline,
                                                                saved,
                                                            ),
                                                            style = typography.metaMedium,
                                                            color = colors.directAdded,
                                                            maxLines = 1,
                                                        )
                                                    }
                                                }
                                            }
                                        }

                                        if (hasAnyBreakdownData) {
                                            OrbitSettingsCardDivider()

                                            Box(
                                                modifier = Modifier
                                                    .fillMaxWidth()
                                                    .padding(
                                                        horizontal = OrbitSpacing.lg,
                                                        vertical = OrbitSpacing.md,
                                                    ),
                                            ) {
                                                SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                                                    breakdownOptions.forEachIndexed { idx, (kind, labelRes) ->
                                                        val selected = breakdownKind == kind
                                                        SegmentedButton(
                                                            selected = selected,
                                                            onClick = {
                                                                if (!selected) {
                                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                                    breakdownKind = kind
                                                                    breakdownExpanded = false
                                                                }
                                                            },
                                                            shape = SegmentedButtonDefaults.itemShape(
                                                                index = idx,
                                                                count = breakdownOptions.size,
                                                            ),
                                                            colors = SegmentedButtonDefaults.colors(
                                                                activeContainerColor = colors.primary,
                                                                activeContentColor = colors.onPrimary,
                                                                inactiveContainerColor = colors.subtleFill,
                                                                inactiveContentColor = colors.fgSecondary,
                                                                activeBorderColor = colors.hairline,
                                                                inactiveBorderColor = colors.hairline,
                                                            ),
                                                            icon = {},
                                                        ) {
                                                            Text(
                                                                text = stringResource(labelRes),
                                                                style = if (selected) typography.metaMedium else typography.meta,
                                                                maxLines = 1,
                                                                softWrap = false,
                                                                overflow = TextOverflow.Ellipsis,
                                                            )
                                                        }
                                                    }
                                                }
                                            }

                                            visibleBreakdownRows.forEachIndexed { idx, row ->
                                                if (idx > 0) {
                                                    OrbitSettingsCardDivider()
                                                }
                                                Row(
                                                    modifier = Modifier
                                                        .fillMaxWidth()
                                                        .heightIn(min = 52.dp)
                                                        .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                                    verticalAlignment = Alignment.CenterVertically,
                                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                                ) {
                                                    if (row.provider != null) {
                                                        OrbitProviderIcon(provider = row.provider, size = 15.dp)
                                                    } else {
                                                        OrbitLucideIcon(
                                                            iconRes = OrbitLucideIcons.Folder,
                                                            contentDescription = null,
                                                            size = 15.dp,
                                                            tint = colors.fgTertiary,
                                                        )
                                                    }
                                                    Column(
                                                        modifier = Modifier.weight(1f),
                                                        verticalArrangement = Arrangement.spacedBy(3.dp),
                                                    ) {
                                                        Row(
                                                            modifier = Modifier.fillMaxWidth(),
                                                            verticalAlignment = Alignment.CenterVertically,
                                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                                        ) {
                                                            Text(
                                                                text = row.label,
                                                                style = typography.subheadMedium,
                                                                color = colors.fgPrimary,
                                                                maxLines = 1,
                                                                overflow = TextOverflow.Ellipsis,
                                                                modifier = Modifier.weight(1f),
                                                            )
                                                            LinearProgressIndicator(
                                                                progress = { row.barFraction },
                                                                modifier = Modifier
                                                                    .width(48.dp)
                                                                    .height(3.5.dp)
                                                                    .clip(CircleShape),
                                                                color = colors.fgSecondary,
                                                                trackColor = colors.subtleFill,
                                                                strokeCap = StrokeCap.Round,
                                                                gapSize = 0.dp,
                                                                drawStopIndicator = {},
                                                            )
                                                            Text(
                                                                text = row.valueText,
                                                                style = typography.codeMedium,
                                                                color = colors.fgPrimary,
                                                                maxLines = 1,
                                                            )
                                                        }
                                                        Row(
                                                            modifier = Modifier.fillMaxWidth(),
                                                            verticalAlignment = Alignment.CenterVertically,
                                                            horizontalArrangement = Arrangement.SpaceBetween,
                                                        ) {
                                                            Text(
                                                                text = stringResource(
                                                                    R.string.w2_settings_usage_tokens_turns_val,
                                                                    row.compactTokens,
                                                                    row.turns,
                                                                ),
                                                                style = typography.meta,
                                                                color = colors.fgTertiary,
                                                                maxLines = 1,
                                                                overflow = TextOverflow.Ellipsis,
                                                                modifier = Modifier.weight(1f),
                                                            )
                                                            Text(
                                                                text = row.shareText,
                                                                style = typography.meta,
                                                                color = colors.fgTertiary,
                                                                maxLines = 1,
                                                            )
                                                        }
                                                    }
                                                }
                                            }

                                            if (hiddenBreakdownCount > 0) {
                                                OrbitSettingsCardDivider()
                                                Box(
                                                    modifier = Modifier
                                                        .fillMaxWidth()
                                                        .heightIn(min = 42.dp)
                                                        .clickable {
                                                            haptics.perform(OrbitHapticTier.SELECTION)
                                                            breakdownExpanded = !breakdownExpanded
                                                        },
                                                    contentAlignment = Alignment.Center,
                                                ) {
                                                    Text(
                                                        text = if (breakdownExpanded) {
                                                            stringResource(R.string.w2_settings_usage_show_less)
                                                        } else {
                                                            stringResource(
                                                                R.string.w2_settings_usage_show_more,
                                                                hiddenBreakdownCount,
                                                            )
                                                        },
                                                        style = typography.metaMedium,
                                                        color = colors.fgSecondary,
                                                    )
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        if (!hasQuotas && !loading) {
                            item(key = "usage_no_quotas_caption") {
                                Text(
                                    text = stringResource(R.string.w2_settings_usage_no_quotas),
                                    style = typography.meta,
                                    color = colors.fgTertiary,
                                    modifier = Modifier.padding(horizontal = OrbitSpacing.xs),
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}
