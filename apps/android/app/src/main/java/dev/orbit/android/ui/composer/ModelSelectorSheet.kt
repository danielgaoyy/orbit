package dev.orbit.android.ui.composer

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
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
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.orbit.android.R
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuOptionRow
import dev.orbit.android.ui.theme.OrbitMenuSectionHeader
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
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
private fun localizedEffortLabel(effort: FfiReasoningEffort, compact: Boolean): String =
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

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ModelSelectorSheet(
    currentProvider: FfiProviderKind,
    currentModel: String?,
    currentEffort: FfiReasoningEffort?,
    hostDetail: FfiHostDetail?,
    isNewSession: Boolean = true,
    onSwitchProvider: (FfiProviderKind) -> Unit = {},
    onSelectEffort: (FfiReasoningEffort) -> Unit = {},
    onSelect: (provider: FfiProviderKind, model: String?, effort: FfiReasoningEffort?) -> Unit,
    onRefreshCatalogs: () -> Unit,
    onDismiss: () -> Unit,
    fastMode: Boolean? = null,
    onToggleFastMode: ((Boolean) -> Unit)? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = LocalHapticFeedback.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val resolvedStore = rememberOrbitStore()
    val storeUi = if (resolvedStore != null) {
        resolvedStore.state.collectAsStateWithLifecycle().value
    } else {
        null
    }

    var selectedProvider by remember(currentProvider) { mutableStateOf(currentProvider) }
    val catalog = remember(hostDetail, selectedProvider) {
        OrbitFormatters.catalogFor(hostDetail, selectedProvider)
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
    val thinkingOptions = activeModelSpec?.thinkingOptions.orEmpty()
    val supportsFast = modelSupportsFastMode(selectedProvider, activeModelSpec)
    val effectiveFastMode = fastMode ?: storeUi?.composer?.fastMode ?: false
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
            // Top Icon-Only Provider Tabs (H-25: zero text labels inside segments so 3–5 providers never crowd)
            if (showProviderTabs) {
                SingleChoiceSegmentedButtonRow(
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    detectedProviders.forEachIndexed { index, provider ->
                        val active = provider == selectedProvider
                        val providerLabel = OrbitFormatters.providerLabel(provider)
                        SegmentedButton(
                            selected = active,
                            onClick = {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                selectedProvider = provider
                                onSwitchProvider(provider)
                            },
                            shape = SegmentedButtonDefaults.itemShape(
                                index = index,
                                count = detectedProviders.size,
                            ),
                            colors = SegmentedButtonDefaults.colors(
                                activeContainerColor = colors.primary,
                                activeContentColor = colors.onPrimary,
                                inactiveContainerColor = colors.surfaceRecessed,
                                inactiveContentColor = colors.fgSecondary,
                                activeBorderColor = colors.primary,
                                inactiveBorderColor = colors.hairline,
                            ),
                            icon = {},
                            modifier = Modifier.semantics {
                                contentDescription = providerLabel
                            },
                        ) {
                            Box(contentAlignment = Alignment.Center) {
                                OrbitProviderIcon(
                                    provider = provider,
                                    size = 18.dp,
                                    modifier = Modifier.alpha(if (active) 1f else 0.72f),
                                )
                            }
                        }
                    }
                }
            }

            // Selected Provider Full-Name Header Row + Refresh Button
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 32.dp)
                    .padding(horizontal = OrbitSpacing.xs),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Row(
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.weight(1f),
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
                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        onRefreshCatalogs()
                    },
                    modifier = Modifier.size(36.dp),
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
                    .heightIn(max = 300.dp)
                    .clip(listShape)
                    .background(colors.canvas, listShape)
                    .border(OrbitSpacing.hairline, colors.hairline, listShape),
                contentPadding = PaddingValues(vertical = OrbitSpacing.xs),
            ) {
                itemsIndexed(
                    items = uniqueModels,
                    key = { idx, spec -> "${selectedProvider.name}:${spec.id}:$idx" },
                ) { _, spec ->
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
                            .background(if (isSelected) colors.subtleFill else Color.Transparent)
                            .clickable {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                if (isSelected) {
                                    onDismiss()
                                    return@clickable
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
                            }
                            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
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
                                        text = localizedEffortLabel(rowResolvedEffort, compact = false),
                                        style = typography.meta,
                                        color = colors.fgMuted,
                                        maxLines = 1,
                                    )
                                }
                                if (isDefaultRow) {
                                    Text(
                                        text = stringResource(R.string.model_picker_default_badge),
                                        style = typography.meta,
                                        color = colors.fgMuted,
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
                                contentDescription = stringResource(R.string.model_picker_selected_a11y),
                                tint = colors.primary,
                                size = 16.dp,
                            )
                        }
                    }
                }
            }

            // Fast Mode Toggle Row — strictly gated on supportsFastMode (hidden for Gemini/Antigravity, H-27)
            if (supportsFast && handleFastToggle != null) {
                val fastRowShape = RoundedCornerShape(12.dp)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(fastRowShape)
                        .background(colors.canvas, fastRowShape)
                        .border(OrbitSpacing.hairline, colors.hairline, fastRowShape)
                        .padding(horizontal = OrbitSpacing.md, vertical = 4.dp),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Row(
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
                        )
                    }
                    Switch(
                        checked = effectiveFastMode,
                        onCheckedChange = { next ->
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            handleFastToggle(next)
                        },
                        colors = SwitchDefaults.colors(
                            checkedThumbColor = Color.White,
                            checkedTrackColor = colors.warning,
                        ),
                    )
                }
            }

            // Pinned Bottom Thinking/Effort Segmented Control (H-26: symmetric 3.dp track padding & crisp centering)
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
                        )
                        selectedEffort?.let { eff ->
                            val optDesc = thinkingOptions.firstOrNull { it.effort == eff }?.description
                            Text(
                                text = localizedEffortDescription(eff, optDesc),
                                style = typography.meta,
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.padding(start = OrbitSpacing.sm),
                            )
                        }
                    }

                    if (thinkingOptions.size <= 5) {
                        val trackShape = CircleShape
                        val compactLabels = thinkingOptions.size >= 4
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(trackShape)
                                .background(colors.surfaceRecessed, trackShape)
                                .border(OrbitSpacing.hairline, colors.hairline, trackShape)
                                .padding(3.dp),
                            horizontalArrangement = Arrangement.spacedBy(2.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            thinkingOptions.forEach { opt ->
                                val active = opt.effort == selectedEffort
                                val fullLabel = localizedEffortLabel(opt.effort, compact = false)
                                val segmentLabel = localizedEffortLabel(opt.effort, compact = compactLabels)
                                Box(
                                    modifier = Modifier
                                        .weight(1f)
                                        .height(34.dp)
                                        .clip(CircleShape)
                                        .background(
                                            if (active) colors.primary else Color.Transparent,
                                            CircleShape,
                                        )
                                        .semantics {
                                            contentDescription = fullLabel
                                            selected = active
                                            role = Role.RadioButton
                                        }
                                        .clickable {
                                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                            selectedEffort = opt.effort
                                            onSelectEffort(opt.effort)
                                            onSelect(selectedProvider, activeModelSpec?.id, opt.effort)
                                        }
                                        .padding(horizontal = 4.dp),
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
                                    )
                                }
                            }
                        }
                    } else {
                        val triggerShape = RoundedCornerShape(10.dp)
                        Box(modifier = Modifier.fillMaxWidth()) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(triggerShape)
                                    .background(colors.subtleFill, triggerShape)
                                    .border(OrbitSpacing.hairline, colors.hairline, triggerShape)
                                    .clickable { thinkingMenuExpanded = true }
                                    .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Text(
                                    text = selectedEffort?.let { localizedEffortLabel(it, compact = false) }
                                        ?: stringResource(R.string.model_picker_auto),
                                    style = typography.subheadMedium,
                                    color = colors.fgPrimary,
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
                                            onSelectEffort(opt.effort)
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
