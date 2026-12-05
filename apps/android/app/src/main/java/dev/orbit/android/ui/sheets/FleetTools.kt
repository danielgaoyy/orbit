package dev.orbit.android.ui.sheets

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.exponentialDecay
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchColors
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewmodel.compose.LocalViewModelStoreOwner
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.createWorkspaceV2
import dev.orbit.android.ui.shell.OrbitHostLabelInput
import dev.orbit.android.ui.shell.OverviewRow
import dev.orbit.android.ui.shell.formatCompactHostCardLabel
import dev.orbit.android.ui.shell.formatCompactHostLabel
import dev.orbit.android.ui.shell.resolveDisambiguatedHostLabels
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitGroupedSectionHeader
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.abs
import uniffi.orbit_ffi_uniffi.ConnectedHostStatus
import uniffi.orbit_ffi_uniffi.FfiExportFormat
import uniffi.orbit_ffi_uniffi.FfiWorkspaceIsolation
import uniffi.orbit_ffi_uniffi.FfiWorktreeCreateMode

/**
 * Resolves the Activity-scoped `OrbitAndroidStore` instance when a sheet's legacy call site
 * does not explicitly pass `store` (e.g., `GitDiffBottomSheet`, `PtyTerminalSheet`, `WorkspaceBoardSheet`),
 * preserving 100% source compatibility with `OrbitAppShell.kt`.
 */
@Composable
internal fun rememberAmbientOrbitStore(explicit: OrbitAndroidStore?): OrbitAndroidStore? {
    if (explicit != null) return explicit
    val owner = LocalViewModelStoreOwner.current ?: return null
    return remember(owner) {
        runCatching {
            ViewModelProvider(owner)[OrbitAndroidStore::class.java]
        }.getOrNull()
    }
}

/**
 * Synchronized horizontal pan state for virtualized `LazyColumn` code, diff, and terminal rows (`P0-3`).
 *
 * Sharing a single Compose `ScrollState` across multiple concurrently measured `.horizontalScroll(...)`
 * rows causes Compose's `ScrollingLayoutNode` to overwrite `maxValue = 0` whenever a short or blank line
 * is measured, snapping horizontal scroll back to `0`. This primitive instead:
 * - Tracks the monotonic maximum horizontal overflow (`contentWidth - viewportWidth`) across rows using
 *   plain fields (zero Compose snapshot state writes during layout measurement).
 * - Drives horizontal panning via `Orientation.Horizontal` `draggable` on the list container so vertical
 *   `LazyColumn` scroll and top-edge `ModalBottomSheet` drag-to-dismiss (`H-35`) remain unobstructed.
 * - Measures each single-line row at unconstrained horizontal width (`Constraints.Infinity`), clips to
 *   the row viewport via `clipToBounds()`, and translates in the graphics layer (`placeWithLayer`) with
 *   zero recomposition or re-measurement per drag frame.
 */
internal class OrbitSyncedHorizontalPanState {
    var offsetPx by mutableFloatStateOf(0f)
        private set

    private var containerWidthPx: Int = 0
    private var maxOverflowPx: Float = 0f
    private var flingJob: Job? = null

    fun onContainerWidthMeasured(widthPx: Int) {
        if (widthPx > 0 && widthPx != containerWidthPx) {
            containerWidthPx = widthPx
            maxOverflowPx = 0f
        }
    }

    fun reportRowMetrics(viewportWidthPx: Int, contentWidthPx: Int) {
        if (viewportWidthPx <= 0) return
        val overflow = (contentWidthPx - viewportWidthPx).coerceAtLeast(0).toFloat()
        if (overflow > maxOverflowPx) {
            maxOverflowPx = overflow
        }
    }

    fun clampedOffsetPx(): Float {
        val max = maxOverflowPx
        return if (max <= 0f) 0f else offsetPx.coerceIn(0f, max)
    }

    fun panBy(dragDeltaPx: Float) {
        cancelFling()
        val max = maxOverflowPx
        if (max <= 0f) {
            if (offsetPx != 0f) offsetPx = 0f
            return
        }
        val current = offsetPx.coerceIn(0f, max)
        val next = (current - dragDeltaPx).coerceIn(0f, max)
        if (next != offsetPx) {
            offsetPx = next
        }
    }

    fun cancelFling() {
        flingJob?.cancel()
        flingJob = null
    }

    fun launchFling(scope: CoroutineScope, velocityPxPerSec: Float) {
        cancelFling()
        val max = maxOverflowPx
        if (max <= 0f || abs(velocityPxPerSec) < 50f) return
        val start = offsetPx.coerceIn(0f, max)
        val initialVelocity = -velocityPxPerSec
        flingJob = scope.launch {
            val anim = Animatable(start)
            anim.updateBounds(lowerBound = 0f, upperBound = max)
            anim.animateDecay(
                initialVelocity = initialVelocity,
                animationSpec = exponentialDecay(frictionMultiplier = 2.0f),
            ) {
                val liveMax = maxOverflowPx
                offsetPx = if (liveMax <= 0f) 0f else value.coerceIn(0f, liveMax)
            }
        }
    }

    fun reset() {
        cancelFling()
        maxOverflowPx = 0f
        offsetPx = 0f
    }
}

@Composable
internal fun rememberOrbitSyncedHorizontalPanState(
    vararg keys: Any?,
): OrbitSyncedHorizontalPanState {
    val state = remember(*keys) { OrbitSyncedHorizontalPanState() }
    DisposableEffect(state) {
        onDispose { state.cancelFling() }
    }
    return state
}

@Composable
internal fun Modifier.orbitSyncedHorizontalPanContainer(
    state: OrbitSyncedHorizontalPanState,
): Modifier {
    val scope = rememberCoroutineScope()
    val draggableState = rememberDraggableState { delta ->
        state.panBy(delta)
    }
    return this
        .layout { measurable, constraints ->
            if (constraints.hasBoundedWidth) {
                state.onContainerWidthMeasured(constraints.maxWidth)
            }
            val placeable = measurable.measure(constraints)
            layout(placeable.width, placeable.height) {
                placeable.place(0, 0)
            }
        }
        .draggable(
            state = draggableState,
            orientation = Orientation.Horizontal,
            onDragStarted = { state.cancelFling() },
            onDragStopped = { velocity -> state.launchFling(scope, velocity) },
        )
}

internal fun Modifier.orbitSyncedHorizontalPanViewport(
    state: OrbitSyncedHorizontalPanState,
): Modifier = this
    .clipToBounds()
    .layout { measurable, constraints ->
        val childConstraints = constraints.copy(
            minWidth = 0,
            maxWidth = Constraints.Infinity,
        )
        val placeable = measurable.measure(childConstraints)
        val viewportWidth = if (constraints.hasBoundedWidth) {
            constraints.maxWidth
        } else {
            placeable.width.coerceAtLeast(constraints.minWidth)
        }
        val viewportHeight = placeable.height.coerceIn(constraints.minHeight, constraints.maxHeight)
        state.reportRowMetrics(
            viewportWidthPx = viewportWidth,
            contentWidthPx = placeable.width,
        )
        layout(viewportWidth, viewportHeight) {
            placeable.placeWithLayer(0, 0) {
                translationX = -state.clampedOffsetPx()
            }
        }
    }

private val SegmentedCardSingle14 = RoundedCornerShape(14.dp)
private val SegmentedCardTop14 = RoundedCornerShape(topStart = 14.dp, topEnd = 14.dp, bottomStart = 0.dp, bottomEnd = 0.dp)
private val SegmentedCardBottom14 = RoundedCornerShape(topStart = 0.dp, topEnd = 0.dp, bottomStart = 14.dp, bottomEnd = 14.dp)

/**
 * Shared circular Material 3 sheet close button (`40.dp` visual circle, native `48.dp` M3 touch
 * target, bounded ripple, and selection haptic).
 */
@Composable
internal fun OrbitSheetCloseButton(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    contentDescription: String = stringResource(R.string.nav_close),
    enabled: Boolean = true,
) {
    val colors = OrbitTheme.colors
    val haptics = rememberOrbitHaptics()
    FilledTonalIconButton(
        onClick = {
            haptics.perform(OrbitHapticTier.SELECTION)
            onClick()
        },
        enabled = enabled,
        modifier = modifier,
        shape = CircleShape,
        colors = IconButtonDefaults.filledTonalIconButtonColors(
            containerColor = colors.tonalContainer,
            contentColor = colors.fgSecondary,
            disabledContainerColor = colors.subtleFill,
            disabledContentColor = colors.fgMuted,
        ),
    ) {
        OrbitLucideIcon(
            iconRes = OrbitLucideIcons.X,
            contentDescription = contentDescription,
            tint = if (enabled) colors.fgSecondary else colors.fgMuted,
            size = 16.dp,
        )
    }
}

/**
 * High-contrast monochrome Material 3 switch colors tuned for both light and dark modes
 * (`onPrimary` thumb over `primary` track; crisp `fgSecondary` thumb over `tonalContainer` when off).
 */
@Composable
internal fun orbitSwitchColors(): SwitchColors {
    val colors = OrbitTheme.colors
    return SwitchDefaults.colors(
        checkedThumbColor = colors.onPrimary,
        checkedTrackColor = colors.primary,
        checkedBorderColor = Color.Transparent,
        uncheckedThumbColor = colors.fgSecondary,
        uncheckedTrackColor = colors.tonalContainer,
        uncheckedBorderColor = colors.borderDefault,
        disabledCheckedThumbColor = colors.fgMuted,
        disabledCheckedTrackColor = colors.subtleFill,
        disabledUncheckedThumbColor = colors.fgMuted,
        disabledUncheckedTrackColor = colors.subtleFill,
        disabledUncheckedBorderColor = colors.hairline,
    )
}

/**
 * Segmented inset-card row slot enabling true `LazyColumn` virtualization while matching
 * `OrbitGroupedInsetCard` visuals (`colors.elevated` over `colors.groupedCanvas` with crisp
 * `0.5.dp` outer hairline strokes and zero doubled horizontal seams between sibling rows).
 */
@Composable
internal fun OrbitSegmentedCardSlot(
    isFirst: Boolean,
    isLast: Boolean,
    modifier: Modifier = Modifier,
    cornerRadius: Dp = 14.dp,
    showBottomDivider: Boolean = !isLast,
    dividerStartPadding: Dp = OrbitSpacing.lg,
    dividerEndPadding: Dp = 0.dp,
    content: @Composable ColumnScope.() -> Unit,
) {
    val colors = OrbitTheme.colors
    val hairline = colors.hairline
    val surfaceModifier = when {
        isFirst && isLast -> {
            val shape = if (cornerRadius == 14.dp) SegmentedCardSingle14 else RoundedCornerShape(cornerRadius)
            Modifier
                .fillMaxWidth()
                .clip(shape)
                .background(colors.elevated, shape)
                .border(OrbitSpacing.hairline, hairline, shape)
        }
        isFirst -> {
            val shape = if (cornerRadius == 14.dp) {
                SegmentedCardTop14
            } else {
                RoundedCornerShape(topStart = cornerRadius, topEnd = cornerRadius, bottomStart = 0.dp, bottomEnd = 0.dp)
            }
            Modifier
                .fillMaxWidth()
                .clip(shape)
                .background(colors.elevated, shape)
                .drawWithContent {
                    drawContent()
                    val strokePx = OrbitSpacing.hairline.toPx()
                    val half = strokePx * 0.5f
                    val radiusPx = cornerRadius.toPx()
                    clipRect {
                        drawRoundRect(
                            color = hairline,
                            topLeft = Offset(half, half),
                            size = Size((size.width - strokePx).coerceAtLeast(0f), size.height + radiusPx),
                            cornerRadius = CornerRadius(radiusPx, radiusPx),
                            style = Stroke(width = strokePx),
                        )
                    }
                }
        }
        isLast -> {
            val shape = if (cornerRadius == 14.dp) {
                SegmentedCardBottom14
            } else {
                RoundedCornerShape(topStart = 0.dp, topEnd = 0.dp, bottomStart = cornerRadius, bottomEnd = cornerRadius)
            }
            Modifier
                .fillMaxWidth()
                .clip(shape)
                .background(colors.elevated, shape)
                .drawWithContent {
                    drawContent()
                    val strokePx = OrbitSpacing.hairline.toPx()
                    val half = strokePx * 0.5f
                    val radiusPx = cornerRadius.toPx()
                    clipRect {
                        drawRoundRect(
                            color = hairline,
                            topLeft = Offset(half, -radiusPx),
                            size = Size(
                                (size.width - strokePx).coerceAtLeast(0f),
                                (size.height + radiusPx - half).coerceAtLeast(0f),
                            ),
                            cornerRadius = CornerRadius(radiusPx, radiusPx),
                            style = Stroke(width = strokePx),
                        )
                    }
                }
        }
        else -> {
            Modifier
                .fillMaxWidth()
                .background(colors.elevated)
                .drawWithContent {
                    drawContent()
                    val strokePx = OrbitSpacing.hairline.toPx()
                    val half = strokePx * 0.5f
                    drawLine(
                        color = hairline,
                        start = Offset(half, 0f),
                        end = Offset(half, size.height),
                        strokeWidth = strokePx,
                    )
                    drawLine(
                        color = hairline,
                        start = Offset(size.width - half, 0f),
                        end = Offset(size.width - half, size.height),
                        strokeWidth = strokePx,
                    )
                }
        }
    }

    Column(modifier = modifier.then(surfaceModifier)) {
        content()
        if (showBottomDivider) {
            HorizontalDivider(
                thickness = OrbitSpacing.hairline,
                color = hairline,
                modifier = Modifier.padding(start = dividerStartPadding, end = dividerEndPadding),
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ToolSheet(
    title: Int,
    onClose: () -> Unit,
    content: @Composable ColumnScope.() -> Unit,
) {
    val colors = OrbitTheme.colors
    ModalBottomSheet(
        onDismissRequest = onClose,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.groupedCanvas,
        contentColor = colors.fgPrimary,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(max = 780.dp)
                .navigationBarsPadding()
                .imePadding()
                .padding(horizontal = OrbitSpacing.lg),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(bottom = OrbitSpacing.sm),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Text(
                    text = stringResource(title),
                    modifier = Modifier.weight(1f),
                    style = OrbitTheme.typography.title,
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                OrbitSheetCloseButton(onClick = onClose)
            }
            content()
        }
    }
}

@Composable
internal fun GlobalSearchSheet(ui: OrbitUiState, store: OrbitAndroidStore, onClose: () -> Unit) {
    val colors = OrbitTheme.colors
    val keyboardController = LocalSoftwareKeyboardController.current
    var query by rememberSaveable { mutableStateOf(ui.globalSearchQuery) }
    var remote by rememberSaveable { mutableStateOf(true) }
    val compactHostLabels = remember(ui.hosts) {
        ui.hosts.associate { host -> host.hostId to formatCompactHostCardLabel(host, ui.hosts) }
    }
    val uniqueHits = remember(ui.globalSearchHits) {
        ui.globalSearchHits.distinctBy { "${it.hostId}::${it.agentId}::${it.seq}" }
    }
    LaunchedEffect(query, remote) {
        delay(220)
        store.runGlobalSearch(query, remote)
    }
    ToolSheet(R.string.search_title, onClose) {
        OutlinedTextField(
            value = query,
            onValueChange = { query = it },
            modifier = Modifier.fillMaxWidth(),
            singleLine = true,
            label = { Text(stringResource(R.string.nav_search)) },
            placeholder = {
                Text(
                    text = stringResource(R.string.search_placeholder),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            },
            trailingIcon = if (query.isNotEmpty()) {
                {
                    IconButton(onClick = { query = "" }) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.X,
                            contentDescription = stringResource(R.string.wave1_shell_sidebar_clear_search),
                            tint = colors.fgMuted,
                            size = 16.dp,
                        )
                    }
                }
            } else {
                null
            },
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
            keyboardActions = KeyboardActions(onSearch = { keyboardController?.hide() }),
        )
        ToggleRow(R.string.search_include_remote, remote) { remote = it }
        if (query.trim().length < 2) {
            Text(
                text = stringResource(R.string.search_empty_prompt),
                style = OrbitTheme.typography.meta,
                color = colors.fgMuted,
                modifier = Modifier.padding(top = OrbitSpacing.xs, bottom = OrbitSpacing.lg),
            )
        } else if (ui.globalSearchQuery == query) {
            if (ui.isSearchingGlobal) {
                LinearProgressIndicator(
                    modifier = Modifier.fillMaxWidth(),
                    color = colors.primary,
                    trackColor = colors.subtleFill,
                )
            } else if (uniqueHits.isEmpty()) {
                Text(
                    text = stringResource(R.string.search_no_results),
                    style = OrbitTheme.typography.subhead,
                    color = colors.fgMuted,
                    modifier = Modifier.padding(vertical = OrbitSpacing.sm),
                )
            }
            if (remote && !ui.isSearchingGlobal) {
                val failedCount = ui.globalSearchRemoteFailed.toInt()
                Text(
                    text = if (failedCount > 0) {
                        stringResource(
                            R.string.search_remote_failed_summary,
                            ui.globalSearchRemoteQueried.toInt(),
                            failedCount,
                        )
                    } else {
                        stringResource(
                            R.string.search_remote_summary,
                            ui.globalSearchRemoteQueried.toInt(),
                        )
                    },
                    style = OrbitTheme.typography.meta,
                    color = if (failedCount > 0) colors.warning else colors.fgSecondary,
                    modifier = Modifier.padding(bottom = OrbitSpacing.xs),
                )
            }
            LazyColumn(
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                contentPadding = PaddingValues(bottom = OrbitSpacing.lg),
            ) {
                items(
                    items = uniqueHits,
                    key = { "${it.hostId}::${it.agentId}::${it.seq}" },
                    contentType = { "search_hit" },
                ) { hit ->
                    val hostLabel = compactHostLabels[hit.hostId]
                        ?: formatCompactHostLabel(hit.hostName)
                    OverviewRow(
                        title = hit.title.ifBlank { hit.projectName },
                        detail = hit.snippet,
                        hostLabel = hostLabel.takeIf { it.isNotBlank() },
                    ) {
                        keyboardController?.hide()
                        store.selectHostAndAgent(hit.hostId, hit.agentId)
                        onClose()
                    }
                }
            }
        }
    }
}

@Composable
internal fun ToggleRow(label: Int, value: Boolean, change: (Boolean) -> Unit) {
    val haptics = rememberOrbitHaptics()
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitSpacing.touchTarget)
            .clip(RoundedCornerShape(10.dp))
            .toggleable(
                value = value,
                role = Role.Switch,
                onValueChange = { next ->
                    haptics.perform(OrbitHapticTier.SELECTION)
                    change(next)
                },
            )
            .padding(vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
    ) {
        Text(
            text = stringResource(label),
            modifier = Modifier.weight(1f),
            style = OrbitTheme.typography.subhead,
            color = OrbitTheme.colors.fgPrimary,
        )
        Switch(
            checked = value,
            onCheckedChange = null,
            colors = orbitSwitchColors(),
        )
    }
}

/**
 * Minimal Fleet Mesh compatibility sheet matching iOS `PersonalRouterAndMeshSheet.swift` (`H-53`, `H-54`).
 * Standalone Personal Agent Router policy forms and FCM test-push diagnostics have been retired;
 * per-host Fleet Mesh participation is configured under `Settings → Hosts`.
 */
@Composable
internal fun RouterSheet(ui: OrbitUiState, store: OrbitAndroidStore, onClose: () -> Unit) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val activeHostId = ui.selectedHostId ?: ui.hosts.firstOrNull()?.hostId
    val meshPeers = remember(activeHostId, ui.fleetMeshSnapshot) {
        if (activeHostId != null) {
            ui.fleetMeshSnapshot[activeHostId].orEmpty()
        } else {
            emptyList()
        }
    }
    val compactPeerLabels = remember(meshPeers) {
        resolveDisambiguatedHostLabels(
            meshPeers.map { peer ->
                OrbitHostLabelInput(
                    hostId = peer.registrationId,
                    displayName = peer.label,
                    hostname = peer.hostname.orEmpty(),
                    fallbackEndpoint = peer.directEndpoints.firstOrNull() ?: peer.relayUrl,
                )
            },
        )
    }

    LaunchedEffect(ui.selectedHostId) {
        store.refreshRouterAndMesh()
    }

    ToolSheet(R.string.w2_settings_host_mesh_section, onClose) {
        Column(
            modifier = Modifier
                .verticalScroll(rememberScrollState())
                .padding(bottom = OrbitSpacing.lg),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
        ) {
            if (ui.isLoadingRouterMesh) {
                LinearProgressIndicator(
                    modifier = Modifier.fillMaxWidth(),
                    color = colors.primary,
                    trackColor = colors.subtleFill,
                )
            }

            OrbitGroupedSectionHeader(title = stringResource(R.string.w2_settings_host_mesh_section))
            OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.Top,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Globe,
                        contentDescription = null,
                        tint = colors.relay,
                        size = 18.dp,
                        modifier = Modifier.padding(top = 2.dp),
                    )
                    Column(
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    ) {
                        Text(
                            text = "Managed per Host",
                            style = typography.subheadSemiBold,
                            color = colors.fgPrimary,
                        )
                        Text(
                            text = "Configure Fleet Mesh participation and pairing per machine in Settings → Hosts.",
                            style = typography.meta,
                            color = colors.fgMuted,
                        )
                    }
                }
            }

            OrbitGroupedSectionHeader(title = stringResource(R.string.router_mesh_section))
            OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                if (meshPeers.isEmpty() || activeHostId == null) {
                    Text(
                        text = stringResource(R.string.router_mesh_empty),
                        style = typography.subhead,
                        color = colors.fgMuted,
                    )
                } else {
                    meshPeers.forEachIndexed { idx, peer ->
                        if (idx > 0) {
                            HorizontalDivider(
                                thickness = OrbitSpacing.hairline,
                                color = colors.hairline,
                                modifier = Modifier.padding(vertical = OrbitSpacing.xs),
                            )
                        }
                        val statusColor = when (peer.status) {
                            ConnectedHostStatus.ONLINE -> colors.directAdded
                            ConnectedHostStatus.CONNECTING -> colors.warning
                            ConnectedHostStatus.ERROR -> colors.dangerRemoved
                            ConnectedHostStatus.DISABLED -> colors.fgMuted
                        }
                        val statusLabel = when (peer.status) {
                            ConnectedHostStatus.ONLINE -> stringResource(R.string.wave1_shell_briefing_online)
                            ConnectedHostStatus.CONNECTING -> stringResource(R.string.wave1_shell_sidebar_fleet_connecting)
                            ConnectedHostStatus.ERROR -> stringResource(R.string.wave1_shell_sidebar_status_error)
                            ConnectedHostStatus.DISABLED -> stringResource(R.string.w2_settings_state_off)
                        }
                        val peerName = compactPeerLabels[peer.registrationId]
                            ?.takeIf { it.isNotBlank() }
                            ?: formatCompactHostLabel(peer.label, peer.hostname ?: peer.registrationId)
                        val peerSubtitle = peer.lastError
                            ?: peer.directEndpoints.firstOrNull()
                            ?: peer.relayUrl
                            ?: statusLabel
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = OrbitSpacing.touchTarget)
                                .clip(RoundedCornerShape(8.dp))
                                .toggleable(
                                    value = peer.enabled,
                                    role = Role.Switch,
                                    onValueChange = { enabled ->
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        store.toggleMeshPeer(activeHostId, peer.registrationId, peer.label, enabled)
                                    },
                                )
                                .padding(vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                        ) {
                            Box(
                                modifier = Modifier
                                    .size(7.dp)
                                    .clip(CircleShape)
                                    .background(statusColor),
                            )
                            Column(
                                modifier = Modifier.weight(1f),
                                verticalArrangement = Arrangement.spacedBy(2.dp),
                            ) {
                                Text(
                                    text = peerName,
                                    style = typography.subheadMedium,
                                    color = colors.fgPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.MiddleEllipsis,
                                )
                                Text(
                                    text = peerSubtitle,
                                    style = typography.meta,
                                    color = if (peer.lastError != null) colors.dangerRemoved else colors.fgMuted,
                                    maxLines = 1,
                                    overflow = TextOverflow.MiddleEllipsis,
                                )
                            }
                            Switch(
                                checked = peer.enabled,
                                onCheckedChange = null,
                                colors = orbitSwitchColors(),
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun ExportSheet(onSelect: (FfiExportFormat?) -> Unit) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    ToolSheet(R.string.export_format_title, { onSelect(null) }) {
        OrbitGroupedInsetCard(modifier = Modifier.padding(bottom = OrbitSpacing.lg)) {
            val options = listOf(
                Triple(R.string.export_markdown, FfiExportFormat.MARKDOWN, OrbitLucideIcons.FileText),
                Triple(R.string.export_json, FfiExportFormat.JSON, OrbitLucideIcons.FileJson2),
                Triple(R.string.export_html, FfiExportFormat.HTML, OrbitLucideIcons.FileCode2),
            )
            options.forEachIndexed { idx, (label, format, iconRes) ->
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitSpacing.touchTarget)
                        .semantics(mergeDescendants = true) {}
                        .clickable(role = Role.Button) {
                            haptics.perform(OrbitHapticTier.ACTION)
                            onSelect(format)
                        }
                        .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                ) {
                    OrbitLucideIcon(
                        iconRes = iconRes,
                        contentDescription = null,
                        tint = colors.fgSecondary,
                        size = 16.dp,
                    )
                    Text(
                        text = stringResource(label),
                        style = typography.subheadMedium,
                        color = colors.fgPrimary,
                        modifier = Modifier.weight(1f),
                    )
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.ChevronRight,
                        contentDescription = null,
                        tint = colors.fgMuted,
                        size = 14.dp,
                    )
                }
                if (idx < options.lastIndex) {
                    HorizontalDivider(
                        thickness = OrbitSpacing.hairline,
                        color = colors.hairline,
                        modifier = Modifier.padding(start = 44.dp),
                    )
                }
            }
        }
    }
}

/**
 * Create Workspace v2 Sheet (`H-34`, `H-46`, `H-47`, `H-59`).
 * Supports `LOCAL` and `WORKTREE` isolation with all three worktree creation modes:
 * `BRANCH_OFF`, `CHECKOUT_BRANCH`, and `CHECKOUT_PR`.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CreateWorkspaceV2Sheet(
    hostId: String?,
    sourceCwd: String,
    projectTitle: String = "",
    store: OrbitAndroidStore,
    onCreated: (() -> Unit)? = null,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val scope = rememberCoroutineScope()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    var titleInput by rememberSaveable(hostId, sourceCwd) { mutableStateOf("") }
    var isolation by rememberSaveable(hostId, sourceCwd) { mutableStateOf(FfiWorkspaceIsolation.WORKTREE) }
    var worktreeMode by rememberSaveable(hostId, sourceCwd) { mutableStateOf(FfiWorktreeCreateMode.BRANCH_OFF) }
    var branchInput by rememberSaveable(hostId, sourceCwd) { mutableStateOf("") }
    var baseRefInput by rememberSaveable(hostId, sourceCwd) { mutableStateOf("") }
    var prNumberInput by rememberSaveable(hostId, sourceCwd) { mutableStateOf("") }
    var submitting by remember(hostId, sourceCwd) { mutableStateOf(false) }
    var errorMessage by remember(hostId, sourceCwd) { mutableStateOf<String?>(null) }

    val createdToast = stringResource(R.string.w2_tools_ws_v2_created_toast)
    val parsedPr = prNumberInput.trim().toUIntOrNull()?.takeIf { it > 0u }
    val canCreate = !submitting &&
        !hostId.isNullOrBlank() &&
        sourceCwd.isNotBlank() &&
        when {
            isolation == FfiWorkspaceIsolation.LOCAL -> true
            worktreeMode == FfiWorktreeCreateMode.CHECKOUT_PR -> parsedPr != null
            worktreeMode == FfiWorktreeCreateMode.CHECKOUT_BRANCH -> branchInput.isNotBlank()
            else -> true
        }

    fun submitCreate() {
        val cleanHost = hostId?.trim().orEmpty()
        if (!canCreate || cleanHost.isEmpty()) return
        submitting = true
        errorMessage = null

        val isWorktree = isolation == FfiWorkspaceIsolation.WORKTREE
        val titleVal = titleInput.trim().ifEmpty { null }
        val modeVal = if (isWorktree) worktreeMode else FfiWorktreeCreateMode.BRANCH_OFF
        val branchVal = if (isWorktree && worktreeMode != FfiWorktreeCreateMode.CHECKOUT_PR) {
            branchInput.trim().ifEmpty { null }
        } else {
            null
        }
        val baseVal = if (isWorktree && worktreeMode == FfiWorktreeCreateMode.BRANCH_OFF) {
            baseRefInput.trim().ifEmpty { null }
        } else {
            null
        }
        val prVal = if (isWorktree && worktreeMode == FfiWorktreeCreateMode.CHECKOUT_PR) parsedPr else null

        scope.launch {
            try {
                val outcome = store.createWorkspaceV2(
                    hostId = cleanHost,
                    sourceCwd = sourceCwd,
                    title = titleVal,
                    isolation = isolation,
                    worktreeMode = modeVal,
                    worktreeBranch = branchVal,
                    baseRef = baseVal,
                    prNumber = prVal,
                )
                when (outcome) {
                    is OrbitScopedOutcome.Success -> {
                        haptics.perform(OrbitHapticTier.SUCCESS)
                        store.showToast(createdToast)
                        store.refreshSelectedHost()
                        onCreated?.invoke()
                        onDismiss()
                    }
                    is OrbitScopedOutcome.Failure -> {
                        haptics.perform(OrbitHapticTier.WARNING)
                        errorMessage = outcome.message
                        store.showToast(outcome.message)
                    }
                    OrbitScopedOutcome.Stale -> Unit
                }
            } finally {
                submitting = false
            }
        }
    }

    ModalBottomSheet(
        onDismissRequest = { if (!submitting) onDismiss() },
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
            // Single-Bar Header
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
                        text = stringResource(R.string.w2_tools_ws_v2_title),
                        style = typography.title,
                        color = colors.fgPrimary,
                        maxLines = 1,
                    )
                    Text(
                        text = projectTitle.ifBlank { OrbitFormatters.shortPath(sourceCwd) },
                        style = typography.code,
                        color = colors.fgMuted,
                        maxLines = 1,
                        overflow = TextOverflow.MiddleEllipsis,
                    )
                }
                OrbitSheetCloseButton(
                    onClick = onDismiss,
                    enabled = !submitting,
                )
            }

            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            Column(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState())
                    .padding(OrbitSpacing.lg),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
            ) {
                // Workspace Title
                OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                    WorkspaceV2TextField(
                        value = titleInput,
                        onValueChange = { titleInput = it },
                        placeholder = stringResource(R.string.w2_tools_ws_v2_name_placeholder),
                        monospace = false,
                        enabled = !submitting,
                    )
                }

                // Isolation Mode: Git Worktree vs Local Directory
                Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp)) {
                    OrbitGroupedSectionHeader(
                        title = stringResource(R.string.w2_tools_ws_v2_isolation_section),
                    )
                    val trackShape = RoundedCornerShape(10.dp)
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(trackShape)
                            .background(colors.code, trackShape)
                            .border(OrbitSpacing.hairline, colors.hairline, trackShape)
                            .padding(2.dp),
                        horizontalArrangement = Arrangement.spacedBy(2.dp),
                    ) {
                        listOf(
                            FfiWorkspaceIsolation.WORKTREE to stringResource(R.string.w2_tools_ws_v2_isolation_worktree),
                            FfiWorkspaceIsolation.LOCAL to stringResource(R.string.w2_tools_ws_v2_isolation_local),
                        ).forEach { (iso, label) ->
                            val selected = isolation == iso
                            val segShape = RoundedCornerShape(8.dp)
                            Box(
                                modifier = Modifier
                                    .weight(1f)
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .clip(segShape)
                                    .background(if (selected) colors.elevated else Color.Transparent, segShape)
                                    .then(
                                        if (selected) Modifier.border(OrbitSpacing.hairline, colors.hairline, segShape)
                                        else Modifier,
                                    )
                                    .selectable(
                                        selected = selected,
                                        enabled = !submitting,
                                        role = Role.Tab,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            isolation = iso
                                        },
                                    )
                                    .padding(horizontal = 8.dp, vertical = 8.dp),
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(
                                    text = label,
                                    style = typography.subheadMedium,
                                    color = if (selected) colors.fgPrimary else colors.fgSecondary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                    }
                }

                // Worktree Mode & Inputs (BRANCH_OFF / CHECKOUT_BRANCH / CHECKOUT_PR)
                if (isolation == FfiWorkspaceIsolation.WORKTREE) {
                    Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp)) {
                        OrbitGroupedSectionHeader(
                            title = stringResource(R.string.w2_tools_ws_v2_mode_section),
                        )
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                val trackShape = RoundedCornerShape(10.dp)
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(trackShape)
                                        .background(colors.code, trackShape)
                                        .border(OrbitSpacing.hairline, colors.hairline, trackShape)
                                        .padding(2.dp),
                                    horizontalArrangement = Arrangement.spacedBy(2.dp),
                                ) {
                                    listOf(
                                        FfiWorktreeCreateMode.BRANCH_OFF to
                                            stringResource(R.string.w2_tools_ws_v2_mode_branch_off),
                                        FfiWorktreeCreateMode.CHECKOUT_BRANCH to
                                            stringResource(R.string.w2_tools_ws_v2_mode_checkout_branch),
                                        FfiWorktreeCreateMode.CHECKOUT_PR to
                                            stringResource(R.string.w2_tools_ws_v2_mode_checkout_pr),
                                    ).forEach { (m, label) ->
                                        val selected = worktreeMode == m
                                        val segShape = RoundedCornerShape(8.dp)
                                        Box(
                                            modifier = Modifier
                                                .weight(1f)
                                                .heightIn(min = OrbitSpacing.touchTarget)
                                                .clip(segShape)
                                                .background(if (selected) colors.elevated else Color.Transparent, segShape)
                                                .then(
                                                    if (selected) Modifier.border(OrbitSpacing.hairline, colors.hairline, segShape)
                                                    else Modifier,
                                                )
                                                .selectable(
                                                    selected = selected,
                                                    enabled = !submitting,
                                                    role = Role.Tab,
                                                    onClick = {
                                                        haptics.perform(OrbitHapticTier.SELECTION)
                                                        worktreeMode = m
                                                    },
                                                )
                                                .padding(horizontal = 6.dp, vertical = 8.dp),
                                            contentAlignment = Alignment.Center,
                                        ) {
                                            Text(
                                                text = label,
                                                style = typography.metaSemiBold,
                                                color = if (selected) colors.fgPrimary else colors.fgSecondary,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }
                                    }
                                }

                                when (worktreeMode) {
                                    FfiWorktreeCreateMode.CHECKOUT_PR -> {
                                        WorkspaceV2TextField(
                                            value = prNumberInput,
                                            onValueChange = { raw ->
                                                prNumberInput = raw.filter { it.isDigit() }
                                            },
                                            placeholder = stringResource(R.string.w2_tools_ws_v2_pr_number_placeholder),
                                            monospace = true,
                                            keyboardType = KeyboardType.Number,
                                            enabled = !submitting,
                                        )
                                    }
                                    FfiWorktreeCreateMode.CHECKOUT_BRANCH -> {
                                        WorkspaceV2TextField(
                                            value = branchInput,
                                            onValueChange = { branchInput = it },
                                            placeholder = stringResource(R.string.w2_tools_ws_v2_branch_required_placeholder),
                                            monospace = true,
                                            enabled = !submitting,
                                        )
                                    }
                                    FfiWorktreeCreateMode.BRANCH_OFF -> {
                                        WorkspaceV2TextField(
                                            value = branchInput,
                                            onValueChange = { branchInput = it },
                                            placeholder = stringResource(R.string.w2_tools_ws_v2_branch_placeholder),
                                            monospace = true,
                                            enabled = !submitting,
                                        )
                                        WorkspaceV2TextField(
                                            value = baseRefInput,
                                            onValueChange = { baseRefInput = it },
                                            placeholder = stringResource(R.string.w2_tools_ws_v2_base_ref_placeholder),
                                            monospace = true,
                                            enabled = !submitting,
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                errorMessage?.let { err ->
                    Text(
                        text = err,
                        style = typography.meta,
                        color = colors.dangerRemoved,
                    )
                }
            }

            // Sticky Bottom CTA Bar
            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(colors.groupedCanvas)
                    .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.md),
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = OrbitSpacing.touchTarget)
                        .clip(CircleShape)
                        .background(colors.elevated, CircleShape)
                        .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                        .clickable(enabled = !submitting, role = Role.Button) {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            onDismiss()
                        }
                        .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = stringResource(R.string.nav_cancel),
                        style = typography.subheadMedium,
                        color = colors.fgSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                Box(
                    modifier = Modifier
                        .weight(2f)
                        .heightIn(min = OrbitSpacing.touchTarget)
                        .clip(CircleShape)
                        .background(if (canCreate) colors.primary else colors.subtleFill, CircleShape)
                        .clickable(enabled = canCreate, role = Role.Button) {
                            haptics.perform(OrbitHapticTier.ACTION)
                            submitCreate()
                        }
                        .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = stringResource(
                            if (submitting) R.string.w2_tools_ws_v2_creating
                            else R.string.w2_tools_ws_v2_create,
                        ),
                        style = typography.subheadSemiBold,
                        color = if (canCreate) colors.onPrimary else colors.fgMuted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }
    }
}

@Composable
private fun WorkspaceV2TextField(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    monospace: Boolean,
    enabled: Boolean,
    keyboardType: KeyboardType = KeyboardType.Text,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val textStyle = if (monospace) typography.code else typography.subhead
    val shape = RoundedCornerShape(10.dp)
    val focusRequester = remember { FocusRequester() }
    val interactionSource = remember { MutableInteractionSource() }
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitSpacing.touchTarget)
            .clip(shape)
            .background(colors.code, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape)
            .clickable(
                interactionSource = interactionSource,
                indication = null,
                enabled = enabled,
            ) {
                focusRequester.requestFocus()
            }
            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
        contentAlignment = Alignment.CenterStart,
    ) {
        if (value.isEmpty()) {
            Text(
                text = placeholder,
                style = textStyle,
                color = colors.fgMuted,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        BasicTextField(
            value = value,
            onValueChange = onValueChange,
            singleLine = true,
            enabled = enabled,
            textStyle = textStyle.copy(color = colors.fgPrimary),
            cursorBrush = SolidColor(colors.primary),
            keyboardOptions = KeyboardOptions(keyboardType = keyboardType),
            modifier = Modifier
                .fillMaxWidth()
                .focusRequester(focusRequester),
        )
    }
}
