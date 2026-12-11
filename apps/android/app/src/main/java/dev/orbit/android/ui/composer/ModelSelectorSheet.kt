package dev.orbit.android.ui.composer

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.ui.theme.OrbitChromeTokens
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuOptionRow
import dev.orbit.android.ui.theme.OrbitMenuSectionHeader
import dev.orbit.android.ui.theme.OrbitPalette
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitRadius
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitHorizontalScrollDrawerArbitration
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import uniffi.orbit_ffi_uniffi.FfiHostDetail
import uniffi.orbit_ffi_uniffi.FfiProviderKind
import uniffi.orbit_ffi_uniffi.FfiProviderModelSpec
import uniffi.orbit_ffi_uniffi.FfiReasoningEffort

/**
 * Desktop/HarmonyOS-parity Fast Mode support rule (`H-27`):
 * strictly gated on `supportsFastMode` and explicitly disabled for Gemini/Antigravity/ACP/third-party CLIs.
 */
internal fun modelSupportsFastMode(
    provider: FfiProviderKind,
    spec: FfiProviderModelSpec?,
): Boolean {
    if (provider != FfiProviderKind.CLAUDE_CODE && provider != FfiProviderKind.CODEX) {
        return false
    }
    return spec?.supportsFastMode == true
}

@Composable
internal fun localizedEffortLabel(effort: FfiReasoningEffort, compact: Boolean): String =
    when (effort) {
        FfiReasoningEffort.OFF -> stringResource(R.string.model_picker_effort_off)
        FfiReasoningEffort.LOW -> stringResource(R.string.model_picker_effort_low)
        FfiReasoningEffort.MEDIUM -> stringResource(
            if (compact) R.string.model_picker_effort_medium_short else R.string.model_picker_effort_medium
        )
        FfiReasoningEffort.HIGH -> stringResource(R.string.model_picker_effort_high)
        FfiReasoningEffort.XHIGH -> stringResource(
            if (compact) R.string.model_picker_effort_xhigh_short else R.string.model_picker_effort_xhigh
        )
        FfiReasoningEffort.MAX -> stringResource(R.string.model_picker_effort_max)
        FfiReasoningEffort.ULTRA -> stringResource(R.string.model_picker_effort_ultra)
    }

@Composable
private fun localizedEffortDescription(
    effort: FfiReasoningEffort,
    fallback: String? = null,
): String =
    when (effort) {
        FfiReasoningEffort.OFF -> stringResource(R.string.model_picker_effort_desc_off)
        FfiReasoningEffort.LOW -> stringResource(R.string.model_picker_effort_desc_low)
        FfiReasoningEffort.MEDIUM -> stringResource(R.string.model_picker_effort_desc_medium)
        FfiReasoningEffort.HIGH -> stringResource(R.string.model_picker_effort_desc_high)
        FfiReasoningEffort.XHIGH -> stringResource(R.string.model_picker_effort_desc_xhigh)
        FfiReasoningEffort.MAX -> stringResource(R.string.model_picker_effort_desc_max)
        FfiReasoningEffort.ULTRA -> stringResource(R.string.model_picker_effort_desc_ultra)
    }.ifBlank { fallback ?: OrbitFormatters.effortDescription(effort) }

private fun snapshotComposerFastMode(store: OrbitAndroidStore): Boolean =
    store.state.value.composer.fastMode

private fun composerFastModeFlow(store: OrbitAndroidStore): Flow<Boolean> =
    store.state
        .map { it.composer.fastMode }
        .distinctUntilChanged()

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ModelSelectorSheet(
    currentProvider: FfiProviderKind,
    currentModel: String?,
    currentEffort: FfiReasoningEffort?,
    hostDetail: FfiHostDetail?,
    isNewSession: Boolean = true,
    onSwitchProvider: (FfiProviderKind) -> Unit = {},
    @Suppress("UNUSED_PARAMETER") onSelectEffort: (FfiReasoningEffort) -> Unit = {},
    onSelect: (provider: FfiProviderKind, model: String?, effort: FfiReasoningEffort?) -> Unit,
    onRefreshCatalogs: () -> Unit,
    onDismiss: () -> Unit,
    fastMode: Boolean? = null,
    onToggleFastMode: ((Boolean) -> Unit)? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val density = LocalDensity.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val resolvedStore = rememberOrbitStore()
    // Collect ONLY `composer.fastMode` when caller omits `fastMode`, avoiding streaming delta recompositions.
    val storeFastMode = if (fastMode == null && resolvedStore != null) {
        val initialFastMode = remember(resolvedStore) {
            snapshotComposerFastMode(resolvedStore)
        }
        remember(resolvedStore) {
            composerFastModeFlow(resolvedStore)
        }.collectAsStateWithLifecycle(initialValue = initialFastMode).value
    } else {
        null
    }

    var selectedProvider by remember(currentProvider) { mutableStateOf(currentProvider) }
    val catalog = remember(hostDetail, selectedProvider, resolvedStore) {
        if (selectedProvider == FfiProviderKind.ACP) {
            val activeAcpId = resolvedStore?.state?.value?.let { st ->
                if (!st.isNewSessionDraft) {
                    hostDetail?.agents?.firstOrNull { it.agentId == st.selectedAgentId }?.acpAgentId
                } else {
                    null
                }
            }
            val acpAgents = hostDetail?.acpAgents.orEmpty()
            val matchedModels = activeAcpId?.takeIf { it.isNotBlank() }?.let { id ->
                acpAgents.firstOrNull { it.spec.id == id }?.availableModels
            }?.takeIf { it.isNotEmpty() }
                ?: acpAgents.firstOrNull { it.installed && it.availableModels.isNotEmpty() }?.availableModels
                ?: emptyList()
            uniffi.orbit_ffi_uniffi.FfiProviderModelCatalog(
                provider = FfiProviderKind.ACP,
                models = matchedModels,
                configuredDefaultModel = null,
                configuredDefaultEffort = null,
            )
        } else {
            OrbitFormatters.catalogFor(hostDetail, selectedProvider)
        }
    }
    var selectedModelId by remember(selectedProvider, currentModel, catalog) {
        mutableStateOf(
            if (selectedProvider == currentProvider) {
                currentModel
                    ?: catalog.configuredDefaultModel
                    ?: catalog.models.firstOrNull { it.isDefault }?.id
                    ?: catalog.models.firstOrNull()?.id
            } else {
                catalog.configuredDefaultModel
                    ?: catalog.models.firstOrNull { it.isDefault }?.id
                    ?: catalog.models.firstOrNull()?.id
            }
        )
    }
    val activeModelSpec: FfiProviderModelSpec? = remember(catalog, selectedModelId) {
        catalog.models.firstOrNull { it.id == selectedModelId }
            ?: catalog.models.firstOrNull { it.isDefault }
            ?: catalog.models.firstOrNull()
    }
    var selectedEffort by remember(selectedProvider, activeModelSpec, currentEffort) {
        mutableStateOf(
            OrbitFormatters.resolveEffort(
                spec = activeModelSpec,
                desired = if (selectedProvider == currentProvider) currentEffort else null,
                catalogDefault = catalog.configuredDefaultEffort,
            )
        )
    }

    val detectedProviders = remember(hostDetail, currentProvider) {
        hostDetail?.host?.availableProviders
            ?.distinct()
            ?.takeIf { it.isNotEmpty() }
            ?: listOf(currentProvider)
    }
    val showProviderTabs = isNewSession && detectedProviders.size > 1
    val thinkingOptions = remember(activeModelSpec) {
        activeModelSpec?.thinkingOptions.orEmpty().distinctBy { it.effort }
    }
    val supportsFast = modelSupportsFastMode(selectedProvider, activeModelSpec)
    val effectiveFastMode = fastMode ?: storeFastMode ?: false
    val handleFastToggle: ((Boolean) -> Unit)? = onToggleFastMode
        ?: resolvedStore?.let { s -> { enabled -> s.setFastMode(enabled) } }

    var thinkingMenuExpanded by remember { mutableStateOf(false) }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.elevated,
        contentColor = colors.fgPrimary,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .padding(horizontal = OrbitSpacing.lg)
                .padding(bottom = OrbitSpacing.lg),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
        ) {
            // Top Icon-Only Provider Tabs (quiet tonal active surface preserves full-color brand mark contrast)
            if (showProviderTabs) {
                val activeTabContainer = if (colors.isDark) colors.tonalContainerHigh else colors.elevated
                if (detectedProviders.size <= 6) {
                    SingleChoiceSegmentedButtonRow(
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        detectedProviders.forEachIndexed { index, provider ->
                            val active = provider == selectedProvider
                            val providerLabel = OrbitFormatters.providerLabel(provider)
                            SegmentedButton(
                                selected = active,
                                onClick = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    selectedProvider = provider
                                    onSwitchProvider(provider)
                                },
                                shape = SegmentedButtonDefaults.itemShape(
                                    index = index,
                                    count = detectedProviders.size,
                                ),
                                colors = SegmentedButtonDefaults.colors(
                                    activeContainerColor = activeTabContainer,
                                    activeContentColor = colors.fgPrimary,
                                    inactiveContainerColor = colors.surfaceRecessed,
                                    inactiveContentColor = colors.fgSecondary,
                                    activeBorderColor = colors.borderStrong,
                                    inactiveBorderColor = colors.hairline,
                                ),
                                icon = {},
                                modifier = Modifier
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .semantics {
                                        contentDescription = providerLabel
                                    },
                            ) {
                                Box(contentAlignment = Alignment.Center) {
                                    OrbitProviderIcon(
                                        provider = provider,
                                        size = 18.dp,
                                        modifier = Modifier.alpha(if (active) 1f else 0.68f),
                                    )
                                }
                            }
                        }
                    }
                } else {
                    val providerListState = rememberLazyListState()
                    val tabShape = RoundedCornerShape(OrbitRadius.lg)
                    LazyRow(
                        state = providerListState,
                        modifier = Modifier
                            .fillMaxWidth()
                            .orbitHorizontalScrollDrawerArbitration(providerListState),
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        items(
                            items = detectedProviders,
                            key = { it.name },
                            contentType = { "provider_tab" },
                        ) { provider ->
                            val active = provider == selectedProvider
                            val providerLabel = OrbitFormatters.providerLabel(provider)
                            Box(
                                modifier = Modifier
                                    .size(OrbitSpacing.touchTarget)
                                    .clip(tabShape)
                                    .background(
                                        if (active) activeTabContainer else colors.surfaceRecessed,
                                        tabShape,
                                    )
                                    .border(
                                        width = if (active) 1.dp else OrbitSpacing.hairline,
                                        color = if (active) colors.borderStrong else colors.hairline,
                                        shape = tabShape,
                                    )
                                    .selectable(
                                        selected = active,
                                        role = Role.Tab,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            selectedProvider = provider
                                            onSwitchProvider(provider)
                                        },
                                    )
                                    .semantics(mergeDescendants = true) {
                                        contentDescription = providerLabel
                                    },
                                contentAlignment = Alignment.Center,
                            ) {
                                OrbitProviderIcon(
                                    provider = provider,
                                    size = 18.dp,
                                    modifier = Modifier.alpha(if (active) 1f else 0.68f),
                                )
                            }
                        }
                    }
                }
            }

            // Selected Provider Full-Name Header Row + 48dp Refresh Button
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = OrbitSpacing.touchTarget)
                    .padding(start = OrbitSpacing.xs),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Row(
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier
                        .weight(1f)
                        .semantics(mergeDescendants = true) { heading() },
                ) {
                    OrbitProviderIcon(
                        provider = selectedProvider,
                        size = 16.dp,
                    )
                    Text(
                        text = OrbitFormatters.providerLabel(selectedProvider),
                        style = typography.subheadSemiBold,
                        color = colors.fgPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                IconButton(
                    onClick = {
                        haptics.perform(OrbitHapticTier.SELECTION)
                        onRefreshCatalogs()
                    },
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.RefreshCw,
                        contentDescription = stringResource(R.string.model_picker_refresh_a11y),
                        tint = colors.fgSecondary,
                        size = 16.dp,
                    )
                }
            }

            // Compact Model List
            val uniqueModels = remember(catalog.models) {
                catalog.models.distinctBy { it.id }
            }
            val listShape = RoundedCornerShape(14.dp)
            LazyColumn(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f, fill = false)
                    .heightIn(max = 320.dp)
                    .clip(listShape)
                    .background(colors.canvas, listShape)
                    .border(OrbitSpacing.hairline, colors.hairline, listShape),
                contentPadding = PaddingValues(vertical = OrbitSpacing.xs),
            ) {
                items(
                    items = uniqueModels,
                    key = { spec -> "${selectedProvider.name}:${spec.id}" },
                    contentType = { "model_row" },
                ) { spec ->
                    val isSelected = spec.id == (activeModelSpec?.id ?: selectedModelId)
                    val displayLabel = remember(selectedProvider, spec.label) {
                        if (selectedProvider == FfiProviderKind.CLAUDE_CODE) {
                            spec.label.removePrefix("Claude ").trim().ifEmpty { spec.label }
                        } else {
                            spec.label
                        }
                    }
                    val rowResolvedEffort = remember(spec, isSelected, selectedEffort, catalog.configuredDefaultEffort) {
                        OrbitFormatters.resolveEffort(
                            spec = spec,
                            desired = if (isSelected) selectedEffort else null,
                            catalogDefault = catalog.configuredDefaultEffort,
                        )
                    }
                    val subLabel = remember(spec) {
                        spec.description.trim().takeIf { it.isNotEmpty() }
                    }
                    val isDefaultRow = spec.id == catalog.configuredDefaultModel ||
                        (catalog.configuredDefaultModel == null && spec.isDefault)

                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = OrbitChromeTokens.MenuMinRowHeight)
                            .background(if (isSelected) colors.subtleFill else Color.Transparent)
                            .selectable(
                                selected = isSelected,
                                role = Role.RadioButton,
                                onClick = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    if (isSelected) {
                                        onDismiss()
                                        return@selectable
                                    }
                                    selectedModelId = spec.id
                                    val nextEffort = OrbitFormatters.resolveEffort(
                                        spec = spec,
                                        desired = selectedEffort,
                                        catalogDefault = catalog.configuredDefaultEffort,
                                    )
                                    selectedEffort = nextEffort
                                    onSelect(selectedProvider, spec.id, nextEffort)
                                    if (spec.thinkingOptions.isEmpty()) {
                                        onDismiss()
                                    }
                                },
                            )
                            .semantics(mergeDescendants = true) {}
                            .padding(
                                horizontal = OrbitSpacing.md,
                                vertical = OrbitChromeTokens.MenuRowVerticalPadding,
                            ),
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Column(
                            modifier = Modifier.weight(1f),
                            verticalArrangement = Arrangement.spacedBy(2.dp),
                        ) {
                            Row(
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Text(
                                    text = displayLabel,
                                    style = if (isSelected) typography.bodySemiBold else typography.body,
                                    color = colors.fgPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f, fill = false),
                                )
                                if (rowResolvedEffort != null) {
                                    Text(
                                        text = localizedEffortLabel(rowResolvedEffort, compact = true),
                                        style = typography.meta,
                                        color = colors.fgMuted,
                                        maxLines = 1,
                                        softWrap = false,
                                    )
                                }
                                if (isDefaultRow) {
                                    Text(
                                        text = stringResource(R.string.model_picker_default_badge),
                                        style = typography.meta,
                                        color = colors.fgMuted,
                                        maxLines = 1,
                                        softWrap = false,
                                        modifier = Modifier
                                            .background(colors.subtleFill, RoundedCornerShape(6.dp))
                                            .padding(horizontal = 6.dp, vertical = 1.dp),
                                    )
                                }
                            }
                            if (subLabel != null) {
                                Text(
                                    text = subLabel,
                                    style = typography.meta,
                                    color = colors.fgSecondary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                        if (isSelected) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Check,
                                contentDescription = null,
                                tint = colors.primary,
                                size = 16.dp,
                            )
                        }
                    }
                }
            }

            // Fast Mode Toggle Row — strictly gated on supportsFastMode (hidden for Gemini/Antigravity, H-27)
            if (supportsFast && handleFastToggle != null) {
                val fastRowShape = RoundedCornerShape(OrbitRadius.lg)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitSpacing.touchTarget)
                        .clip(fastRowShape)
                        .background(colors.canvas, fastRowShape)
                        .border(OrbitSpacing.hairline, colors.hairline, fastRowShape)
                        .toggleable(
                            value = effectiveFastMode,
                            role = Role.Switch,
                            onValueChange = { next ->
                                haptics.perform(OrbitHapticTier.SELECTION)
                                handleFastToggle(next)
                            },
                        )
                        .semantics(mergeDescendants = true) {}
                        .padding(horizontal = OrbitSpacing.md, vertical = 6.dp),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Row(
                        modifier = Modifier.weight(1f),
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Zap,
                            contentDescription = null,
                            tint = if (effectiveFastMode) colors.warning else colors.fgSecondary,
                            size = 15.dp,
                        )
                        Text(
                            text = stringResource(R.string.composer_fast_mode_label),
                            style = typography.subheadMedium,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    Switch(
                        checked = effectiveFastMode,
                        onCheckedChange = null,
                        colors = SwitchDefaults.colors(
                            checkedThumbColor = if (colors.isDark) {
                                OrbitPalette.DarkActionPrimaryFg
                            } else {
                                Color.White
                            },
                            checkedTrackColor = colors.warning,
                        ),
                    )
                }
            }

            // Pinned Bottom Thinking/Effort Segmented Control (auto-falls back to dropdown at large fontScale)
            if (thinkingOptions.isNotEmpty()) {
                HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
                Column(
                    modifier = Modifier.fillMaxWidth(),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = OrbitSpacing.xs),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            text = stringResource(R.string.model_picker_thinking),
                            style = typography.subheadMedium,
                            color = colors.fgSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.semantics { heading() },
                        )
                        selectedEffort?.let { eff ->
                            val optDesc = thinkingOptions.firstOrNull { it.effort == eff }?.description
                            Text(
                                text = localizedEffortDescription(eff, optDesc),
                                style = typography.meta,
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier
                                    .weight(1f, fill = false)
                                    .padding(start = OrbitSpacing.sm),
                            )
                        }
                    }

                    val useEffortDropdown = thinkingOptions.size > 5 ||
                        (thinkingOptions.size >= 4 && density.fontScale >= 1.35f) ||
                        (thinkingOptions.size == 5 && density.fontScale >= 1.25f)

                    if (!useEffortDropdown) {
                        val trackShape = CircleShape
                        val compactLabels = thinkingOptions.size >= 4
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(trackShape)
                                .background(colors.surfaceRecessed, trackShape)
                                .border(OrbitSpacing.hairline, colors.hairline, trackShape)
                                .padding(horizontal = 3.dp),
                            horizontalArrangement = Arrangement.spacedBy(2.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            thinkingOptions.forEach { opt ->
                                val active = opt.effort == selectedEffort
                                val fullLabel = localizedEffortLabel(opt.effort, compact = false)
                                val segmentLabel = localizedEffortLabel(opt.effort, compact = compactLabels)
                                val segInteraction = remember(opt.effort) { MutableInteractionSource() }
                                val segRipple = remember(active, colors.onPrimary) {
                                    if (active) {
                                        ripple(bounded = true, color = colors.onPrimary)
                                    } else {
                                        ripple(bounded = true)
                                    }
                                }
                                Box(
                                    modifier = Modifier
                                        .weight(1f)
                                        .heightIn(min = OrbitSpacing.touchTarget)
                                        .selectable(
                                            selected = active,
                                            interactionSource = segInteraction,
                                            indication = null,
                                            role = Role.RadioButton,
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                selectedEffort = opt.effort
                                                onSelect(selectedProvider, activeModelSpec?.id, opt.effort)
                                            },
                                        )
                                        .semantics(mergeDescendants = true) {
                                            contentDescription = fullLabel
                                        }
                                        .padding(vertical = 4.dp),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Box(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = 40.dp)
                                            .clip(CircleShape)
                                            .background(
                                                if (active) colors.primary else Color.Transparent,
                                                CircleShape,
                                            )
                                            .indication(segInteraction, segRipple)
                                            .padding(horizontal = 4.dp, vertical = 6.dp),
                                        contentAlignment = Alignment.Center,
                                    ) {
                                        Text(
                                            text = segmentLabel,
                                            style = if (active) typography.metaSemiBold else typography.metaMedium,
                                            color = if (active) colors.onPrimary else colors.fgSecondary,
                                            maxLines = 1,
                                            softWrap = false,
                                            overflow = TextOverflow.Ellipsis,
                                            textAlign = TextAlign.Center,
                                            modifier = Modifier.clearAndSetSemantics {},
                                        )
                                    }
                                }
                            }
                        }
                    } else {
                        val triggerShape = RoundedCornerShape(10.dp)
                        val triggerLabel = selectedEffort?.let { localizedEffortLabel(it, compact = false) }
                            ?: stringResource(R.string.model_picker_auto)
                        Box(modifier = Modifier.fillMaxWidth()) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitChromeTokens.MenuMinRowHeight)
                                    .clip(triggerShape)
                                    .background(colors.subtleFill, triggerShape)
                                    .border(OrbitSpacing.hairline, colors.hairline, triggerShape)
                                    .clickable(role = Role.Button) {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        thinkingMenuExpanded = true
                                    }
                                    .semantics(mergeDescendants = true) {}
                                    .padding(
                                        horizontal = OrbitSpacing.md,
                                        vertical = OrbitChromeTokens.MenuRowVerticalPadding,
                                    ),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Text(
                                    text = triggerLabel,
                                    style = typography.subheadMedium,
                                    color = colors.fgPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f),
                                )
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.ChevronDown,
                                    contentDescription = null,
                                    tint = colors.fgSecondary,
                                    size = OrbitSpacing.iconSm,
                                )
                            }
                            OrbitCompactDropdownMenu(
                                expanded = thinkingMenuExpanded,
                                onDismissRequest = { thinkingMenuExpanded = false },
                                width = 264.dp,
                            ) {
                                OrbitMenuSectionHeader(
                                    title = stringResource(R.string.model_picker_reasoning_effort),
                                )
                                thinkingOptions.forEach { opt ->
                                    val isCurrent = opt.effort == selectedEffort
                                    OrbitMenuOptionRow(
                                        title = localizedEffortLabel(opt.effort, compact = false),
                                        subtitle = localizedEffortDescription(opt.effort, opt.description)
                                            .takeIf { it.isNotBlank() },
                                        selected = isCurrent,
                                        onClick = {
                                            thinkingMenuExpanded = false
                                            selectedEffort = opt.effort
                                            onSelect(selectedProvider, activeModelSpec?.id, opt.effort)
                                        },
                                    )
                                }
                            }
                        }
                    }
                }
            } else {
                Spacer(modifier = Modifier.size(OrbitSpacing.xs))
            }
        }
    }
}
