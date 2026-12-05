package dev.orbit.android.ui.sheets

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PersistableBundle
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.orbit.android.R
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiCloudSyncState
import uniffi.orbit_ffi_uniffi.FfiCloudSyncStatus
import uniffi.orbit_ffi_uniffi.FfiGitHubDeviceFlowStart

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CloudSyncSheet(
    deviceLinkControls: @Composable () -> Unit,
    status: FfiCloudSyncStatus?,
    deviceFlow: FfiGitHubDeviceFlowStart?,
    isBusy: Boolean,
    errorMessage: String?,
    onRefreshStatus: () -> Unit,
    onStartDeviceFlow: (clientIdOverride: String?) -> Unit,
    onCancelDeviceFlow: () -> Unit,
    onLoginWithToken: (token: String) -> Unit,
    onGeneratePassphrase: suspend () -> String,
    onUnlockWithPassphrase: (passphrase: String) -> Unit,
    onSyncNow: () -> Unit,
    onSetAutoSync: (Boolean) -> Unit,
    onDisconnect: (clearLocalHosts: Boolean) -> Unit,
    onShowToast: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.groupedCanvas,
        contentColor = colors.fgPrimary,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.88f)
                .imePadding()
                .navigationBarsPadding(),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = OrbitSpacing.lg)
                    .padding(bottom = OrbitSpacing.sm),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Cloud,
                    contentDescription = null,
                    tint = colors.fgPrimary,
                    size = 20.dp,
                )
                Text(
                    text = stringResource(R.string.w2_settings_item_cloud_sync),
                    style = typography.title,
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                OrbitSheetCloseButton(
                    onClick = onDismiss,
                    contentDescription = stringResource(R.string.w2_settings_close),
                )
            }

            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            CloudSyncContent(
                deviceLinkControls = deviceLinkControls,
                status = status,
                deviceFlow = deviceFlow,
                isBusy = isBusy,
                errorMessage = errorMessage,
                onRefreshStatus = onRefreshStatus,
                onStartDeviceFlow = onStartDeviceFlow,
                onCancelDeviceFlow = onCancelDeviceFlow,
                onLoginWithToken = onLoginWithToken,
                onGeneratePassphrase = onGeneratePassphrase,
                onUnlockWithPassphrase = onUnlockWithPassphrase,
                onSyncNow = onSyncNow,
                onSetAutoSync = onSetAutoSync,
                onDisconnect = onDisconnect,
                onShowToast = onShowToast,
                modifier = Modifier.weight(1f),
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun CloudSyncContent(
    deviceLinkControls: (@Composable () -> Unit)? = null,
    status: FfiCloudSyncStatus?,
    deviceFlow: FfiGitHubDeviceFlowStart?,
    isBusy: Boolean,
    errorMessage: String?,
    onRefreshStatus: () -> Unit,
    onStartDeviceFlow: (clientIdOverride: String?) -> Unit,
    onCancelDeviceFlow: () -> Unit,
    onLoginWithToken: (token: String) -> Unit,
    onGeneratePassphrase: suspend () -> String,
    onUnlockWithPassphrase: (passphrase: String) -> Unit,
    onSyncNow: () -> Unit,
    onSetAutoSync: (Boolean) -> Unit,
    onDisconnect: (clearLocalHosts: Boolean) -> Unit,
    onShowToast: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val haptics = rememberOrbitHaptics()
    val pullState = rememberPullToRefreshState()

    val syncState = status?.state ?: FfiCloudSyncState.SIGNED_OUT
    val oauthConfigured = status?.githubOauthConfigured == true

    var useTokenAuth by remember { mutableStateOf(false) }
    var clientIdInput by remember { mutableStateOf(status?.githubClientIdOverride.orEmpty()) }
    var tokenInput by remember { mutableStateOf("") }
    var passphraseInput by remember { mutableStateOf("") }
    var confirmPassphraseInput by remember { mutableStateOf("") }
    var generatedRecoveryKey by remember { mutableStateOf<String?>(null) }
    var localValidationError by remember { mutableStateOf<String?>(null) }
    var confirmDisconnect by remember { mutableStateOf(false) }
    var isPullRefreshing by remember { mutableStateOf(false) }

    val mismatchMsg = stringResource(R.string.w2_settings_sync_passphrase_mismatch)

    LaunchedEffect(Unit) {
        onRefreshStatus()
    }

    fun copyText(label: String, text: String, sensitive: Boolean = false) {
        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        val clip = ClipData.newPlainText(label, text)
        if (sensitive && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            clip.description.extras = PersistableBundle().apply {
                putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
            }
        }
        cm?.setPrimaryClip(clip)
        haptics.perform(OrbitHapticTier.SELECTION)
        onShowToast(context.getString(R.string.w2_settings_copied_toast, label))
    }

    fun openUrl(url: String) {
        val parsed = runCatching { Uri.parse(url.trim()) }.getOrNull() ?: return
        if (!parsed.scheme.equals("https", ignoreCase = true) || parsed.host.isNullOrBlank()) {
            onShowToast("Blocked non-HTTPS link")
            return
        }
        runCatching {
            context.startActivity(Intent(Intent.ACTION_VIEW, parsed))
        }
    }

    if (confirmDisconnect) {
        AlertDialog(
            onDismissRequest = { confirmDisconnect = false },
            containerColor = colors.surfaceOverlay,
            titleContentColor = colors.fgPrimary,
            textContentColor = colors.fgSecondary,
            title = {
                Text(
                    text = stringResource(R.string.w2_settings_sync_disconnect_title),
                    style = typography.title,
                )
            },
            text = {
                Text(
                    text = stringResource(R.string.w2_settings_sync_disconnect_msg),
                    style = typography.subhead,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        confirmDisconnect = false
                        haptics.perform(OrbitHapticTier.WARNING)
                        onDisconnect(false)
                    },
                ) {
                    Text(
                        text = stringResource(R.string.w2_settings_sync_disconnect),
                        color = colors.dangerRemoved,
                        style = typography.subheadSemiBold,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmDisconnect = false }) {
                    Text(
                        text = stringResource(R.string.w2_settings_action_cancel),
                        color = colors.fgSecondary,
                        style = typography.subheadMedium,
                    )
                }
            },
        )
    }

    PullToRefreshBox(
        isRefreshing = isPullRefreshing,
        onRefresh = {
            if (isPullRefreshing) return@PullToRefreshBox
            haptics.perform(OrbitHapticTier.SELECTION)
            isPullRefreshing = true
            scope.launch {
                try {
                    onRefreshStatus()
                    delay(240L)
                } finally {
                    isPullRefreshing = false
                }
            }
        },
        state = pullState,
        modifier = modifier.fillMaxSize(),
        indicator = {
            PullToRefreshDefaults.Indicator(
                state = pullState,
                isRefreshing = isPullRefreshing,
                containerColor = colors.elevated,
                color = colors.primary,
                modifier = Modifier.align(Alignment.TopCenter),
            )
        },
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .verticalScroll(rememberScrollState())
                .padding(OrbitSpacing.lg),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.lg),
        ) {
            if (deviceLinkControls != null) {
                OrbitGroupedInsetCard(
                    contentPadding = PaddingValues(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                ) {
                    deviceLinkControls()
                }
            }

            // Status summary header
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .semantics(mergeDescendants = true) {}
                    .padding(horizontal = OrbitSpacing.xs),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(
                    text = stringResource(R.string.w2_settings_sync_header),
                    style = typography.metaMedium,
                    color = colors.fgMuted,
                )
                val (badgeText, badgeColor) = when (syncState) {
                    FfiCloudSyncState.READY ->
                        stringResource(R.string.w2_settings_sync_connected) to colors.directAdded
                    FfiCloudSyncState.SYNCING ->
                        stringResource(R.string.w2_settings_sync_syncing) to colors.warning
                    FfiCloudSyncState.LOCKED ->
                        stringResource(R.string.w2_settings_sync_locked) to colors.warning
                    FfiCloudSyncState.ERROR ->
                        stringResource(R.string.w2_settings_sync_error) to colors.dangerRemoved
                    FfiCloudSyncState.SIGNED_OUT ->
                        stringResource(R.string.w2_settings_sync_not_connected) to colors.fgMuted
                }
                Text(
                    text = badgeText,
                    style = typography.metaSemiBold,
                    color = badgeColor,
                )
            }

            OrbitGroupedInsetCard(
                contentPadding = PaddingValues(OrbitSpacing.md),
            ) {
                Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md)) {
                    when (syncState) {
                        FfiCloudSyncState.SIGNED_OUT -> {
                            if (deviceFlow != null) {
                                Text(
                                    text = stringResource(R.string.w2_settings_sync_enter_code),
                                    style = typography.subheadSemiBold,
                                    color = colors.fgPrimary,
                                )
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(10.dp))
                                        .background(colors.subtleFill)
                                        .padding(start = OrbitSpacing.md, end = OrbitSpacing.xs, top = 6.dp, bottom = 6.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    Text(
                                        text = deviceFlow.userCode,
                                        style = typography.title.copy(
                                            fontFamily = FontFamily.Monospace,
                                            fontFeatureSettings = "tnum",
                                            letterSpacing = 1.sp,
                                        ),
                                        color = colors.fgPrimary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                    TextButton(
                                        onClick = { copyText("Device code", deviceFlow.userCode) },
                                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.Copy,
                                            contentDescription = null,
                                            tint = colors.primary,
                                            size = 14.dp,
                                        )
                                        Spacer(modifier = Modifier.size(4.dp))
                                        Text(
                                            text = stringResource(R.string.w2_settings_action_copy),
                                            style = typography.metaSemiBold,
                                            color = colors.primary,
                                            maxLines = 1,
                                        )
                                    }
                                }
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    PrimaryCloudButton(
                                        label = stringResource(R.string.w2_settings_sync_copy_open_github),
                                        busy = false,
                                        onClick = {
                                            copyText("Device code", deviceFlow.userCode)
                                            openUrl(deviceFlow.verificationUri)
                                        },
                                        modifier = Modifier.weight(1f),
                                    )
                                    Box(
                                        modifier = Modifier
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .clip(RoundedCornerShape(10.dp))
                                            .background(colors.subtleFill)
                                            .clickable(role = Role.Button) {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                onCancelDeviceFlow()
                                            }
                                            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                        contentAlignment = Alignment.Center,
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_settings_action_cancel),
                                            style = typography.subheadMedium,
                                            color = colors.fgSecondary,
                                            maxLines = 1,
                                        )
                                    }
                                }
                            } else {
                                Text(
                                    text = stringResource(R.string.w2_settings_sync_intro),
                                    style = typography.subhead,
                                    color = colors.fgSecondary,
                                )

                                if (!useTokenAuth) {
                                    if (!oauthConfigured) {
                                        CloudTextField(
                                            value = clientIdInput,
                                            onValueChange = { clientIdInput = it },
                                            placeholder = "GitHub OAuth Client ID (Ov23li…)",
                                            secret = false,
                                        )
                                    }
                                    PrimaryCloudButton(
                                        label = stringResource(R.string.w2_settings_sync_sign_in_github),
                                        busy = isBusy,
                                        onClick = {
                                            localValidationError = null
                                            onStartDeviceFlow(clientIdInput.trim().ifEmpty { null })
                                        },
                                    )
                                } else {
                                    CloudTextField(
                                        value = tokenInput,
                                        onValueChange = { tokenInput = it },
                                        placeholder = "GitHub Personal Access Token (gist scope)",
                                        secret = true,
                                    )
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        PrimaryCloudButton(
                                            label = if (isBusy) {
                                                stringResource(R.string.w2_settings_sync_verifying)
                                            } else {
                                                stringResource(R.string.w2_settings_sync_continue_token)
                                            },
                                            busy = isBusy,
                                            enabled = tokenInput.isNotBlank() && !isBusy,
                                            onClick = {
                                                localValidationError = null
                                                val pat = tokenInput.trim()
                                                tokenInput = ""
                                                onLoginWithToken(pat)
                                            },
                                            modifier = Modifier.weight(1f),
                                        )
                                        TextButton(
                                            onClick = {
                                                openUrl(
                                                    "https://github.com/settings/tokens/new?scopes=gist&description=Orbit%20Cloud%20Sync"
                                                )
                                            },
                                            contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
                                        ) {
                                            Text(
                                                text = stringResource(R.string.w2_settings_sync_create_pat),
                                                style = typography.metaSemiBold,
                                                color = colors.primary,
                                                maxLines = 1,
                                            )
                                        }
                                    }
                                }

                                TextButton(
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        useTokenAuth = !useTokenAuth
                                        localValidationError = null
                                    },
                                    contentPadding = PaddingValues(horizontal = 4.dp, vertical = 8.dp),
                                ) {
                                    Text(
                                        text = if (useTokenAuth) {
                                            stringResource(R.string.w2_settings_sync_use_device)
                                        } else {
                                            stringResource(R.string.w2_settings_sync_use_token)
                                        },
                                        style = typography.metaMedium,
                                        color = colors.fgMuted,
                                    )
                                }
                            }
                        }

                        FfiCloudSyncState.LOCKED -> {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Column(
                                    modifier = Modifier.weight(1f),
                                    verticalArrangement = Arrangement.spacedBy(2.dp),
                                ) {
                                    Text(
                                        text = "@${status?.accountLogin ?: "github"}",
                                        style = typography.subheadSemiBold,
                                        color = colors.fgPrimary,
                                    )
                                    Text(
                                        text = if (status?.remoteVaultExists == true) {
                                            stringResource(R.string.w2_settings_sync_vault_found)
                                        } else {
                                            stringResource(R.string.w2_settings_sync_vault_create)
                                        },
                                        style = typography.meta,
                                        color = colors.fgSecondary,
                                    )
                                }
                                TextButton(
                                    onClick = { confirmDisconnect = true },
                                    contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
                                ) {
                                    Text(
                                        text = stringResource(R.string.w2_settings_sync_disconnect),
                                        style = typography.metaSemiBold,
                                        color = colors.dangerRemoved,
                                        maxLines = 1,
                                    )
                                }
                            }

                            generatedRecoveryKey?.let { key ->
                                Column(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(10.dp))
                                        .background(colors.subtleFill)
                                        .padding(start = OrbitSpacing.sm, end = OrbitSpacing.xs, top = 4.dp, bottom = OrbitSpacing.sm),
                                    verticalArrangement = Arrangement.spacedBy(4.dp),
                                ) {
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        horizontalArrangement = Arrangement.SpaceBetween,
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_settings_sync_recovery_key),
                                            style = typography.metaSemiBold,
                                            color = colors.directAdded,
                                            modifier = Modifier.weight(1f),
                                        )
                                        TextButton(
                                            onClick = { copyText("Recovery Key", key, sensitive = true) },
                                            contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
                                        ) {
                                            Text(
                                                text = stringResource(R.string.w2_settings_action_copy),
                                                style = typography.metaSemiBold,
                                                color = colors.primary,
                                                maxLines = 1,
                                            )
                                        }
                                    }
                                    Text(
                                        text = key,
                                        style = typography.code,
                                        color = colors.fgPrimary,
                                        modifier = Modifier.padding(end = OrbitSpacing.xs),
                                    )
                                }
                            }

                            CloudTextField(
                                value = passphraseInput,
                                onValueChange = { passphraseInput = it },
                                placeholder = if (status?.remoteVaultExists == true) {
                                    "Sync Passphrase or Recovery Key"
                                } else {
                                    "Create Sync Passphrase"
                                },
                                secret = true,
                            )

                            if (status?.remoteVaultExists != true && generatedRecoveryKey == null) {
                                CloudTextField(
                                    value = confirmPassphraseInput,
                                    onValueChange = { confirmPassphraseInput = it },
                                    placeholder = "Confirm Sync Passphrase",
                                    secret = true,
                                )
                            }

                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                PrimaryCloudButton(
                                    label = if (isBusy) {
                                        stringResource(R.string.w2_settings_sync_unlocking)
                                    } else if (status?.remoteVaultExists == true) {
                                        stringResource(R.string.w2_settings_sync_unlock_action)
                                    } else {
                                        stringResource(R.string.w2_settings_sync_encrypt_action)
                                    },
                                    busy = isBusy,
                                    enabled = passphraseInput.isNotBlank() && !isBusy,
                                    onClick = {
                                        if (status?.remoteVaultExists != true &&
                                            generatedRecoveryKey == null &&
                                            passphraseInput != confirmPassphraseInput
                                        ) {
                                            localValidationError = mismatchMsg
                                            return@PrimaryCloudButton
                                        }
                                        localValidationError = null
                                        val pass = passphraseInput
                                        passphraseInput = ""
                                        confirmPassphraseInput = ""
                                        generatedRecoveryKey = null
                                        onUnlockWithPassphrase(pass)
                                    },
                                    modifier = Modifier.weight(1f),
                                )

                                if (status?.remoteVaultExists != true) {
                                    Row(
                                        modifier = Modifier
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .clip(RoundedCornerShape(10.dp))
                                            .background(colors.subtleFill)
                                            .semantics(mergeDescendants = true) {}
                                            .clickable(role = Role.Button) {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                scope.launch {
                                                    val rec = onGeneratePassphrase()
                                                    if (rec.isNotBlank()) {
                                                        generatedRecoveryKey = rec
                                                        passphraseInput = rec
                                                        confirmPassphraseInput = rec
                                                    }
                                                }
                                            }
                                            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.Lock,
                                            contentDescription = null,
                                            tint = colors.fgPrimary,
                                            size = 14.dp,
                                        )
                                        Text(
                                            text = stringResource(R.string.w2_settings_sync_generate),
                                            style = typography.metaSemiBold,
                                            color = colors.fgPrimary,
                                            maxLines = 1,
                                        )
                                    }
                                }
                            }
                        }

                        FfiCloudSyncState.READY,
                        FfiCloudSyncState.SYNCING,
                        FfiCloudSyncState.ERROR -> {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Column(
                                    modifier = Modifier.weight(1f),
                                    verticalArrangement = Arrangement.spacedBy(2.dp),
                                ) {
                                    Text(
                                        text = "@${status?.accountLogin ?: "github"}",
                                        style = typography.subheadSemiBold,
                                        color = colors.fgPrimary,
                                    )
                                    Text(
                                        text = "${status?.syncedHostCount ?: 0u} hosts · ${status?.syncedProjectCount ?: 0u} projects · rev #${status?.lastVaultRevision ?: 0uL}",
                                        style = typography.meta,
                                        color = colors.fgMuted,
                                        maxLines = 2,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }

                                val syncContentColor = if (!isBusy) colors.onPrimary else colors.fgMuted
                                Button(
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.ACTION)
                                        onSyncNow()
                                    },
                                    enabled = !isBusy,
                                    shape = RoundedCornerShape(10.dp),
                                    colors = ButtonDefaults.buttonColors(
                                        containerColor = colors.primary,
                                        contentColor = colors.onPrimary,
                                        disabledContainerColor = colors.subtleFill,
                                        disabledContentColor = colors.fgMuted,
                                    ),
                                    contentPadding = PaddingValues(horizontal = 14.dp, vertical = 10.dp),
                                    modifier = Modifier.heightIn(min = 40.dp),
                                ) {
                                    if (isBusy) {
                                        CircularProgressIndicator(
                                            modifier = Modifier.size(13.dp),
                                            strokeWidth = 1.8.dp,
                                            color = syncContentColor,
                                        )
                                    } else {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.RefreshCw,
                                            contentDescription = null,
                                            tint = syncContentColor,
                                            size = 14.dp,
                                        )
                                    }
                                    Spacer(modifier = Modifier.size(6.dp))
                                    Text(
                                        text = stringResource(R.string.w2_settings_sync_now),
                                        style = typography.metaSemiBold,
                                        color = syncContentColor,
                                        maxLines = 1,
                                    )
                                }
                            }

                            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

                            val autoSyncOn = status?.autoSyncEnabled == true
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .clip(RoundedCornerShape(8.dp))
                                    .toggleable(
                                        value = autoSyncOn,
                                        role = Role.Switch,
                                        onValueChange = { next ->
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            onSetAutoSync(next)
                                        },
                                    )
                                    .padding(vertical = 6.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                            ) {
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(
                                        text = stringResource(R.string.w2_settings_sync_auto),
                                        style = typography.subhead,
                                        color = colors.fgPrimary,
                                    )
                                    Text(
                                        text = stringResource(R.string.w2_settings_sync_auto_desc),
                                        style = typography.meta,
                                        color = colors.fgMuted,
                                    )
                                }
                                Switch(
                                    checked = autoSyncOn,
                                    onCheckedChange = null,
                                    colors = orbitSwitchColors(),
                                )
                            }

                            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.SpaceBetween,
                            ) {
                                status?.gistHtmlUrl?.takeIf { it.isNotBlank() }?.let { url ->
                                    TextButton(
                                        onClick = { openUrl(url) },
                                        contentPadding = PaddingValues(horizontal = 4.dp, vertical = 8.dp),
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.ArrowUpRight,
                                            contentDescription = null,
                                            tint = colors.fgSecondary,
                                            size = 14.dp,
                                        )
                                        Spacer(modifier = Modifier.size(4.dp))
                                        Text(
                                            text = stringResource(R.string.w2_settings_sync_view_gist),
                                            style = typography.metaMedium,
                                            color = colors.fgSecondary,
                                            maxLines = 1,
                                        )
                                    }
                                } ?: Spacer(modifier = Modifier.size(1.dp))

                                TextButton(
                                    onClick = { confirmDisconnect = true },
                                    contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
                                ) {
                                    Text(
                                        text = stringResource(R.string.w2_settings_sync_disconnect),
                                        style = typography.metaSemiBold,
                                        color = colors.dangerRemoved,
                                        maxLines = 1,
                                    )
                                }
                            }
                        }
                    }

                    val displayErr = localValidationError ?: errorMessage ?: status?.lastError
                    if (!displayErr.isNullOrBlank()) {
                        Text(
                            text = displayErr,
                            style = typography.meta,
                            color = colors.dangerRemoved,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun CloudTextField(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    secret: Boolean,
    imeAction: ImeAction = ImeAction.Done,
    onImeAction: (() -> Unit)? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val focusRequester = remember { FocusRequester() }
    val interactionSource = remember { MutableInteractionSource() }
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitSpacing.touchTarget)
            .clip(RoundedCornerShape(10.dp))
            .background(colors.subtleFill)
            .clickable(
                interactionSource = interactionSource,
                indication = null,
            ) {
                focusRequester.requestFocus()
            }
            .padding(horizontal = 12.dp, vertical = 12.dp),
        contentAlignment = Alignment.CenterStart,
    ) {
        if (value.isEmpty()) {
            Text(
                text = placeholder,
                style = typography.subhead,
                color = colors.fgMuted,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        BasicTextField(
            value = value,
            onValueChange = onValueChange,
            singleLine = true,
            visualTransformation = if (secret) PasswordVisualTransformation() else VisualTransformation.None,
            textStyle = typography.code.copy(color = colors.fgPrimary),
            cursorBrush = SolidColor(colors.primary),
            keyboardOptions = KeyboardOptions(
                autoCorrectEnabled = false,
                imeAction = imeAction,
            ),
            keyboardActions = if (onImeAction != null) {
                KeyboardActions(onDone = { onImeAction() })
            } else {
                KeyboardActions.Default
            },
            modifier = Modifier
                .fillMaxWidth()
                .focusRequester(focusRequester),
        )
    }
}

@Composable
private fun PrimaryCloudButton(
    label: String,
    busy: Boolean,
    enabled: Boolean = !busy,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val containerColor = if (enabled) colors.primary else colors.subtleFill
    val contentColor = if (enabled) colors.onPrimary else colors.fgMuted
    Row(
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = OrbitSpacing.touchTarget)
            .clip(RoundedCornerShape(10.dp))
            .background(containerColor)
            .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.Center,
    ) {
        if (busy) {
            CircularProgressIndicator(
                modifier = Modifier.size(15.dp),
                strokeWidth = 2.dp,
                color = contentColor,
            )
            Spacer(modifier = Modifier.size(8.dp))
        }
        Text(
            text = label,
            style = typography.subheadSemiBold,
            color = contentColor,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
    }
}
