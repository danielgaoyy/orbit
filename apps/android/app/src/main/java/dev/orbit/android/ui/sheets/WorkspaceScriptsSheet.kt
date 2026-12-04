package dev.orbit.android.ui.sheets

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.SystemClock
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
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
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.requestWorkspaceScripts
import dev.orbit.android.store.startWorkspaceScript
import dev.orbit.android.store.stopWorkspaceScript
import dev.orbit.android.store.workspaceScripts
import dev.orbit.android.ui.stage.LocalExternalLinkOpener
import dev.orbit.android.ui.stage.OrbitExternalLinkMode
import dev.orbit.android.ui.stage.openExternalLink
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuActionRow
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiWorkspaceScriptInfo
import uniffi.orbit_ffi_uniffi.FfiWorkspaceScriptKind
import uniffi.orbit_ffi_uniffi.FfiWorkspaceScriptStatus

private fun formatWorkspaceScriptSummary(script: FfiWorkspaceScriptInfo): String {
    val err = script.lastError?.trim().orEmpty()
    if (err.isNotEmpty()) return err
    val url = script.proxyUrl?.trim().orEmpty()
    if (url.isNotEmpty()) return url
    val port = script.port
    if (port != null && port > 0u) {
        return ":$port · ${script.command}"
    }
    return script.command
}

/**
 * Workspace Dev Scripts Sheet (`H-34`, `H-45`, `H-47`, `H-59`).
 * Lists workspace dev scripts from `store.workspaceScripts(workspaceId)`, displays live status,
 * kind, port/proxy endpoint, errors, Start/Stop controls, and bounded PullToRefreshBox backed
 * by `OrbitHostRequestScope`.
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
fun WorkspaceScriptsSheet(
    hostId: String?,
    workspaceId: String?,
    workspaceTitle: String = "",
    store: OrbitAndroidStore,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val pullRefreshState = rememberPullToRefreshState()

    val ui by store.state.collectAsStateWithLifecycle()
    val cleanHost = hostId?.trim().orEmpty()
    val cleanWs = workspaceId?.trim().orEmpty()

    val scripts = remember(ui.hostDetail?.revision, ui.hostDetail?.host?.hostId, cleanHost, cleanWs) {
        if (cleanHost.isNotEmpty() && cleanWs.isNotEmpty()) {
            store.workspaceScripts(cleanWs, hostId = cleanHost)
        } else {
            emptyList()
        }
    }

    var isRefreshing by remember(cleanHost, cleanWs) { mutableStateOf(false) }
    var busyScripts by remember(cleanHost, cleanWs) { mutableStateOf<Set<String>>(emptySet()) }
    val proxyCopiedToast = stringResource(R.string.w2_tools_scripts_proxy_copied)

    LaunchedEffect(cleanHost, cleanWs) {
        if (cleanHost.isNotEmpty() && cleanWs.isNotEmpty()) {
            val outcome = store.requestWorkspaceScripts(hostId = cleanHost, workspaceId = cleanWs)
            if (outcome is OrbitScopedOutcome.Failure) {
                store.showToast(outcome.message)
            }
        }
    }

    fun triggerPullRefresh() {
        if (isRefreshing || cleanHost.isEmpty() || cleanWs.isEmpty()) return
        isRefreshing = true
        haptics.perform(OrbitHapticTier.SELECTION)
        scope.launch {
            val startedAt = SystemClock.elapsedRealtime()
            try {
                val outcome = store.requestWorkspaceScripts(hostId = cleanHost, workspaceId = cleanWs)
                val elapsed = SystemClock.elapsedRealtime() - startedAt
                if (elapsed < 160L) {
                    delay(160L - elapsed)
                }
                if (outcome is OrbitScopedOutcome.Failure) {
                    store.showToast(outcome.message)
                }
            } finally {
                isRefreshing = false
            }
        }
    }

    fun toggleScript(script: FfiWorkspaceScriptInfo) {
        if (cleanHost.isEmpty() || cleanWs.isEmpty() || script.name in busyScripts) return
        val isRunning = script.status == FfiWorkspaceScriptStatus.RUNNING
        busyScripts = busyScripts + script.name
        haptics.perform(OrbitHapticTier.ACTION)
        scope.launch {
            try {
                val outcome = if (isRunning) {
                    store.stopWorkspaceScript(
                        hostId = cleanHost,
                        workspaceId = cleanWs,
                        scriptName = script.name,
                    )
                } else {
                    store.startWorkspaceScript(
                        hostId = cleanHost,
                        workspaceId = cleanWs,
                        scriptName = script.name,
                    )
                }
                when (outcome) {
                    is OrbitScopedOutcome.Failure -> {
                        haptics.perform(OrbitHapticTier.WARNING)
                        store.showToast(outcome.message)
                    }
                    is OrbitScopedOutcome.Success -> {
                        store.requestWorkspaceScripts(hostId = cleanHost, workspaceId = cleanWs)
                    }
                    OrbitScopedOutcome.Stale -> Unit
                }
            } finally {
                busyScripts = busyScripts - script.name
            }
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
                .fillMaxHeight(0.90f)
                .navigationBarsPadding(),
        ) {
            // Single-Bar Header: Title + Subtitle + Close
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = OrbitSpacing.lg)
                    .padding(bottom = OrbitSpacing.sm),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    Text(
                        text = stringResource(R.string.w2_tools_scripts_title),
                        style = typography.title,
                        color = colors.fgPrimary,
                        maxLines = 1,
                    )
                    val subtitle = workspaceTitle.ifBlank { cleanWs }
                    if (subtitle.isNotBlank()) {
                        Text(
                            text = subtitle,
                            style = typography.code,
                            color = colors.fgMuted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                Box(
                    modifier = Modifier
                        .size(36.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill, CircleShape)
                        .clickable {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onDismiss()
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.X,
                        contentDescription = stringResource(R.string.nav_close),
                        tint = colors.fgSecondary,
                        size = 16.dp,
                    )
                }
            }

            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            PullToRefreshBox(
                isRefreshing = isRefreshing,
                onRefresh = { triggerPullRefresh() },
                state = pullRefreshState,
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth(),
                indicator = {
                    PullToRefreshDefaults.Indicator(
                        state = pullRefreshState,
                        isRefreshing = isRefreshing,
                        containerColor = colors.elevated,
                        color = colors.primary,
                        modifier = Modifier.align(Alignment.TopCenter),
                    )
                },
            ) {
                if (cleanHost.isEmpty() || cleanWs.isEmpty()) {
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .verticalScroll(rememberScrollState())
                            .padding(OrbitSpacing.xl),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = stringResource(R.string.w2_tools_scripts_no_workspace),
                            style = typography.subhead,
                            color = colors.fgMuted,
                            textAlign = TextAlign.Center,
                        )
                    }
                } else if (scripts.isEmpty()) {
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .verticalScroll(rememberScrollState())
                            .padding(OrbitSpacing.xl),
                        contentAlignment = Alignment.Center,
                    ) {
                        Column(
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.SquareTerminal,
                                contentDescription = null,
                                tint = colors.fgMuted,
                                size = 26.dp,
                            )
                            Text(
                                text = stringResource(R.string.w2_tools_scripts_empty),
                                style = typography.subhead,
                                color = colors.fgSecondary,
                                textAlign = TextAlign.Center,
                            )
                        }
                    }
                } else {
                    LazyColumn(
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(OrbitSpacing.lg),
                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    ) {
                        itemsIndexed(
                            items = scripts,
                            key = { idx, script -> "script:${script.workspaceId}:${script.name}:$idx" },
                        ) { _, script ->
                            val running = script.status == FfiWorkspaceScriptStatus.RUNNING
                            val busy = script.name in busyScripts
                            val statusColor = when (script.status) {
                                FfiWorkspaceScriptStatus.RUNNING -> colors.directAdded
                                FfiWorkspaceScriptStatus.FAILED -> colors.dangerRemoved
                                FfiWorkspaceScriptStatus.STOPPED -> colors.fgMuted
                            }
                            val statusLabel = stringResource(
                                when (script.status) {
                                    FfiWorkspaceScriptStatus.RUNNING -> R.string.w2_tools_scripts_status_running
                                    FfiWorkspaceScriptStatus.FAILED -> R.string.w2_tools_scripts_status_failed
                                    FfiWorkspaceScriptStatus.STOPPED -> R.string.w2_tools_scripts_status_stopped
                                },
                            )
                            val kindLabel = stringResource(
                                when (script.kind) {
                                    FfiWorkspaceScriptKind.SERVICE -> R.string.w2_tools_scripts_kind_service
                                    FfiWorkspaceScriptKind.COMMAND -> R.string.w2_tools_scripts_kind_command
                                },
                            )
                            val summary = remember(script) { formatWorkspaceScriptSummary(script) }
                            val hasError = !script.lastError.isNullOrBlank()
                            val proxyUrl = script.proxyUrl?.trim()?.takeIf { it.isNotEmpty() }

                            OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    Box(
                                        modifier = Modifier
                                            .size(9.dp)
                                            .clip(CircleShape)
                                            .background(statusColor),
                                    )

                                    Column(
                                        modifier = Modifier.weight(1f),
                                        verticalArrangement = Arrangement.spacedBy(3.dp),
                                    ) {
                                        Row(
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                                        ) {
                                            Text(
                                                text = script.name,
                                                style = typography.subheadSemiBold,
                                                color = colors.fgPrimary,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                                modifier = Modifier.weight(1f, fill = false),
                                            )
                                            Box(
                                                modifier = Modifier
                                                    .clip(RoundedCornerShape(6.dp))
                                                    .background(colors.subtleFill)
                                                    .padding(horizontal = 6.dp, vertical = 1.dp),
                                            ) {
                                                Text(
                                                    text = kindLabel,
                                                    style = typography.meta,
                                                    color = colors.fgMuted,
                                                    maxLines = 1,
                                                )
                                            }
                                            Text(
                                                text = statusLabel,
                                                style = typography.metaMedium,
                                                color = statusColor,
                                                maxLines = 1,
                                            )
                                        }

                                        Text(
                                            text = summary,
                                            style = typography.code,
                                            color = if (hasError) colors.dangerRemoved else colors.fgMuted,
                                            maxLines = 2,
                                            overflow = TextOverflow.Ellipsis,
                                        )

                                        if (proxyUrl != null) {
                                            val externalOpener = LocalExternalLinkOpener.current
                                            val composeHaptics = LocalHapticFeedback.current
                                            val toolbarArgb = colors.canvas.toArgb()
                                            var proxyMenuExpanded by remember(proxyUrl) { mutableStateOf(false) }

                                            fun copyProxyUrl() {
                                                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                                cm?.setPrimaryClip(ClipData.newPlainText("script_proxy_url", proxyUrl))
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                store.showToast(proxyCopiedToast)
                                            }

                                            fun openProxyUrl(mode: OrbitExternalLinkMode) {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                val opened = externalOpener?.invoke(proxyUrl, mode)
                                                    ?: openExternalLink(
                                                        context = context,
                                                        rawUrl = proxyUrl,
                                                        isDark = colors.isDark,
                                                        toolbarColorArgb = toolbarArgb,
                                                        mode = mode,
                                                    )
                                                if (!opened) copyProxyUrl()
                                            }

                                            Box {
                                                Row(
                                                    modifier = Modifier
                                                        .clip(RoundedCornerShape(6.dp))
                                                        .combinedClickable(
                                                            onClick = { openProxyUrl(OrbitExternalLinkMode.SMART) },
                                                            onLongClick = {
                                                                composeHaptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                                                proxyMenuExpanded = true
                                                            },
                                                        )
                                                        .padding(vertical = 2.dp),
                                                    verticalAlignment = Alignment.CenterVertically,
                                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                                ) {
                                                    OrbitLucideIcon(
                                                        iconRes = OrbitLucideIcons.Globe,
                                                        contentDescription = null,
                                                        tint = colors.info,
                                                        size = 12.dp,
                                                    )
                                                    Text(
                                                        text = proxyUrl,
                                                        style = typography.metaMedium,
                                                        color = colors.info,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis,
                                                    )
                                                }
                                                OrbitCompactDropdownMenu(
                                                    expanded = proxyMenuExpanded,
                                                    onDismissRequest = { proxyMenuExpanded = false },
                                                    width = 212.dp,
                                                ) {
                                                    OrbitMenuActionRow(
                                                        title = stringResource(R.string.wave1_shell_link_open_in_browser),
                                                        lucideIconRes = OrbitLucideIcons.Globe,
                                                        onClick = {
                                                            proxyMenuExpanded = false
                                                            openProxyUrl(OrbitExternalLinkMode.EXTERNAL_BROWSER)
                                                        },
                                                    )
                                                    OrbitMenuActionRow(
                                                        title = stringResource(R.string.wave1_shell_link_copy),
                                                        lucideIconRes = OrbitLucideIcons.Copy,
                                                        onClick = {
                                                            proxyMenuExpanded = false
                                                            copyProxyUrl()
                                                        },
                                                    )
                                                }
                                            }
                                        }
                                    }

                                    Row(
                                        modifier = Modifier
                                            .height(34.dp)
                                            .clip(CircleShape)
                                            .background(
                                                if (running) {
                                                    colors.dangerRemoved.copy(alpha = if (colors.isDark) 0.18f else 0.12f)
                                                } else {
                                                    colors.primary
                                                },
                                                CircleShape,
                                            )
                                            .clickable(enabled = !busy) { toggleScript(script) }
                                            .padding(horizontal = 12.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                                    ) {
                                        if (busy) {
                                            CircularProgressIndicator(
                                                modifier = Modifier.size(12.dp),
                                                strokeWidth = 1.6.dp,
                                                color = if (running) colors.dangerRemoved else colors.onPrimary,
                                            )
                                        } else {
                                            OrbitLucideIcon(
                                                iconRes = if (running) OrbitLucideIcons.Square else OrbitLucideIcons.Play,
                                                contentDescription = null,
                                                tint = if (running) colors.dangerRemoved else colors.onPrimary,
                                                size = 12.dp,
                                            )
                                        }
                                        Text(
                                            text = stringResource(
                                                if (running) R.string.w2_tools_scripts_stop
                                                else R.string.w2_tools_scripts_start,
                                            ),
                                            style = typography.metaSemiBold,
                                            color = if (running) colors.dangerRemoved else colors.onPrimary,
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
