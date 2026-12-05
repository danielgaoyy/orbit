package dev.orbit.android.ui.sheets

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.SystemClock
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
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
import androidx.compose.ui.semantics.Role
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
import dev.orbit.android.ui.shell.formatCompactHostCardLabel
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
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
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
@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class, ExperimentalLayoutApi::class)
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
    val composeHaptics = LocalHapticFeedback.current
    val externalOpener = LocalExternalLinkOpener.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val pullRefreshState = rememberPullToRefreshState()
    val toolbarArgb = colors.canvas.toArgb()

    val cleanHost = hostId?.trim().orEmpty()
    val cleanWs = workspaceId?.trim().orEmpty()

    val initialScripts = remember(store, cleanHost, cleanWs) {
        if (cleanHost.isNotEmpty() && cleanWs.isNotEmpty()) {
            store.workspaceScripts(cleanWs, hostId = cleanHost)
        } else {
            emptyList()
        }
    }
    val scriptsFlow = remember(store, cleanHost, cleanWs) {
        store.state
            .map { snap ->
                if (cleanHost.isEmpty() || cleanWs.isEmpty()) {
                    emptyList()
                } else {
                    snap.detailForHost(cleanHost)?.workspaceScripts?.get(cleanWs).orEmpty()
                }
            }
            .distinctUntilChanged()
    }
    val scripts by scriptsFlow.collectAsStateWithLifecycle(initialValue = initialScripts)
    val scriptKeys = remember(scripts) {
        assignStableUniqueKeys(scripts) { script -> "script:${script.workspaceId}:${script.name}" }
    }

    val compactHostLabelFlow = remember(store, cleanHost) {
        store.state
            .map { snap ->
                if (cleanHost.isEmpty() || snap.hosts.size <= 1) {
                    null
                } else {
                    snap.hosts.firstOrNull { it.hostId == cleanHost }
                        ?.let { formatCompactHostCardLabel(it, snap.hosts) }
                        ?.takeIf { it.isNotBlank() }
                }
            }
            .distinctUntilChanged()
    }
    val compactHostLabel by compactHostLabelFlow.collectAsStateWithLifecycle(initialValue = null)

    val baseSubtitle = workspaceTitle.trim().ifBlank { cleanWs }
    val headerSubtitle = remember(compactHostLabel, baseSubtitle) {
        when {
            !compactHostLabel.isNullOrBlank() && baseSubtitle.isNotBlank() -> "$compactHostLabel · $baseSubtitle"
            baseSubtitle.isNotBlank() -> baseSubtitle
            else -> compactHostLabel
        }
    }

    var isRefreshing by remember(cleanHost, cleanWs) { mutableStateOf(false) }
    var busyScripts by remember(cleanHost, cleanWs) { mutableStateOf<Set<String>>(emptySet()) }
    val proxyCopiedToast = stringResource(R.string.w2_tools_scripts_proxy_copied)
    val openLinkLabel = stringResource(R.string.wave1_shell_link_open)
    val moreActionsLabel = stringResource(R.string.nav_more_actions)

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
        contentWindowInsets = { WindowInsets(0, 0, 0, 0) },
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .imePadding()
                .fillMaxHeight(ORBIT_TOOL_SHEET_HEIGHT_FRACTION),
        ) {
            OrbitToolSheetHeader(
                title = stringResource(R.string.w2_tools_scripts_title),
                subtitle = headerSubtitle,
                subtitleIsCode = true,
                subtitleOverflow = TextOverflow.MiddleEllipsis,
                onClose = onDismiss,
            )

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
                        contentPadding = PaddingValues(
                            start = OrbitSpacing.lg,
                            end = OrbitSpacing.lg,
                            top = OrbitSpacing.md,
                            bottom = OrbitSpacing.xl,
                        ),
                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    ) {
                        itemsIndexed(
                            items = scripts,
                            key = { idx, _ -> scriptKeys[idx] },
                            contentType = { _, _ -> "workspace_script" },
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
                                    verticalAlignment = Alignment.Top,
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    Box(
                                        modifier = Modifier
                                            .padding(top = 5.dp)
                                            .size(9.dp)
                                            .clip(CircleShape)
                                            .background(statusColor),
                                    )

                                    Column(
                                        modifier = Modifier.weight(1f),
                                        verticalArrangement = Arrangement.spacedBy(4.dp),
                                    ) {
                                        Text(
                                            text = script.name,
                                            style = typography.subheadSemiBold,
                                            color = colors.fgPrimary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )

                                        FlowRow(
                                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                                            verticalArrangement = Arrangement.spacedBy(4.dp),
                                            itemVerticalAlignment = Alignment.CenterVertically,
                                        ) {
                                            Box(
                                                modifier = Modifier
                                                    .clip(RoundedCornerShape(6.dp))
                                                    .background(colors.subtleFill)
                                                    .padding(horizontal = 6.dp, vertical = 2.dp),
                                            ) {
                                                Text(
                                                    text = kindLabel,
                                                    style = typography.meta,
                                                    color = colors.fgMuted,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                            Text(
                                                text = statusLabel,
                                                style = typography.metaMedium,
                                                color = statusColor,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }

                                        Text(
                                            text = summary,
                                            style = typography.code.copy(fontFeatureSettings = "tnum"),
                                            color = if (hasError) colors.dangerRemoved else colors.fgMuted,
                                            maxLines = 2,
                                            overflow = TextOverflow.Ellipsis,
                                        )

                                        if (proxyUrl != null) {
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
                                                        .minimumInteractiveComponentSize()
                                                        .clip(RoundedCornerShape(8.dp))
                                                        .combinedClickable(
                                                            onClickLabel = openLinkLabel,
                                                            role = Role.Button,
                                                            onLongClickLabel = moreActionsLabel,
                                                            onClick = { openProxyUrl(OrbitExternalLinkMode.SMART) },
                                                            onLongClick = {
                                                                composeHaptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                                                proxyMenuExpanded = true
                                                            },
                                                        )
                                                        .padding(horizontal = 6.dp, vertical = 6.dp),
                                                    verticalAlignment = Alignment.CenterVertically,
                                                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                                                ) {
                                                    OrbitLucideIcon(
                                                        iconRes = OrbitLucideIcons.Globe,
                                                        contentDescription = null,
                                                        tint = colors.info,
                                                        size = 12.dp,
                                                    )
                                                    Text(
                                                        text = proxyUrl,
                                                        style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                                                        color = colors.info,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.MiddleEllipsis,
                                                    )
                                                }
                                                OrbitCompactDropdownMenu(
                                                    expanded = proxyMenuExpanded,
                                                    onDismissRequest = { proxyMenuExpanded = false },
                                                    width = 252.dp,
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

                                    Button(
                                        onClick = { toggleScript(script) },
                                        enabled = !busy,
                                        shape = CircleShape,
                                        contentPadding = PaddingValues(horizontal = 14.dp, vertical = 8.dp),
                                        colors = if (running) {
                                            ButtonDefaults.buttonColors(
                                                containerColor = colors.dangerBg,
                                                contentColor = colors.dangerRemoved,
                                                disabledContainerColor = colors.dangerBg.copy(alpha = 0.6f),
                                                disabledContentColor = colors.dangerRemoved.copy(alpha = 0.6f),
                                            )
                                        } else {
                                            ButtonDefaults.buttonColors(
                                                containerColor = colors.primary,
                                                contentColor = colors.onPrimary,
                                                disabledContainerColor = colors.primary.copy(alpha = 0.55f),
                                                disabledContentColor = colors.onPrimary.copy(alpha = 0.8f),
                                            )
                                        },
                                        modifier = Modifier
                                            .defaultMinSize(minWidth = 1.dp, minHeight = 36.dp)
                                            .heightIn(min = 36.dp),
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
                                                size = 12.dp,
                                            )
                                        }
                                        Spacer(modifier = Modifier.width(5.dp))
                                        Text(
                                            text = stringResource(
                                                if (running) R.string.w2_tools_scripts_stop
                                                else R.string.w2_tools_scripts_start,
                                            ),
                                            style = typography.metaSemiBold,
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
        }
    }
}
