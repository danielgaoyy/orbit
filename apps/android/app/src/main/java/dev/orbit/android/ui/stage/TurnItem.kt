package dev.orbit.android.ui.stage

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.annotation.DrawableRes
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.previewRewindAgentParity
import dev.orbit.android.store.rewindAgentParity
import dev.orbit.android.ui.theme.LocalOrbitAppInForeground
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuActionRow
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitHorizontalScrollDrawerArbitration
import dev.orbit.android.ui.theme.rememberAmbientMotionActive
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import dev.orbit.android.ui.theme.rememberReducedMotion
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiAgentMessageDeliveryStatus
import uniffi.orbit_ffi_uniffi.FfiAgentMessageKind
import uniffi.orbit_ffi_uniffi.FfiDiffFile
import uniffi.orbit_ffi_uniffi.FfiDiffLineKind
import uniffi.orbit_ffi_uniffi.FfiPromptBadge
import uniffi.orbit_ffi_uniffi.FfiRewindPreview
import uniffi.orbit_ffi_uniffi.FfiRichBlock
import uniffi.orbit_ffi_uniffi.FfiStepDisplayMode
import uniffi.orbit_ffi_uniffi.FfiTimelineItem
import uniffi.orbit_ffi_uniffi.FfiToolCallDetail
import uniffi.orbit_ffi_uniffi.FfiToolStatus
import uniffi.orbit_ffi_uniffi.FfiToolStepDescriptor
import uniffi.orbit_ffi_uniffi.FfiToolStepKind
import uniffi.orbit_ffi_uniffi.FfiTurnFileDiffSummary

internal fun startsWithOrbitProtocolEnvelope(raw: String): Boolean {
    val trimmed = raw.trimStart()
    return trimmed.startsWith("<orbit-", ignoreCase = true) ||
        trimmed.startsWith("<WORKSPACE_RULES", ignoreCase = true) ||
        trimmed.startsWith("<WORKFLOW_INSTRUCTION", ignoreCase = true) ||
        trimmed.startsWith("<ATTACHED_CONTEXT", ignoreCase = true)
}

private val ORBIT_SYSTEM_FULL_REGEX = Regex(
    """^<orbit-system\b[^>]*>\s*\n?([\s\S]*?)\n?\s*</orbit-system>$""",
    RegexOption.IGNORE_CASE,
)
private val ORBIT_SYSTEM_OPEN_REGEX = Regex("""^<orbit-system\b[^>]*>\s*""", RegexOption.IGNORE_CASE)
private val ORBIT_SYSTEM_CLOSE_REGEX = Regex("""\s*</orbit-system>\s*$""", RegexOption.IGNORE_CASE)
private val ORBIT_FLEET_NOISE_REGEX = Regex(
    """<orbit-fleet-(?:state|delta)\b[^>]*>[\s\S]*?</orbit-fleet-(?:state|delta)>""",
    RegexOption.IGNORE_CASE,
)
private val ORBIT_SYSTEM_NOISE_ENVELOPE_REGEX = Regex(
    """^<orbit-system\b[^>]*\bkind\s*=\s*["'](?:agent-notification|heartbeat)["']""",
    RegexOption.IGNORE_CASE,
)

private fun unescapeBasicXml(raw: String): String = raw
    .replace("&lt;", "<")
    .replace("&gt;", ">")
    .replace("&quot;", "\"")
    .replace("&#39;", "'")
    .replace("&apos;", "'")
    .replace("&amp;", "&")

/**
 * Unwraps leading/enclosing `<orbit-system>` envelopes, strips `<orbit-fleet-state>` /
 * `<orbit-fleet-delta>` and `<WORKFLOW_INSTRUCTION>` scaffolding, and returns `""` for pure
 * system noise (`agent-notification`, `heartbeat`, or bare protocol envelopes). Leaves regular
 * prose untouched even if it quotes `<orbit-system>` inline.
 */
internal fun cleanDelegatedDirectiveText(raw: String): String {
    var text = raw.replace("\r\n", "\n").replace('\r', '\n').trim()
    if (text.isEmpty()) return ""
    if (ORBIT_SYSTEM_NOISE_ENVELOPE_REGEX.containsMatchIn(text)) return ""

    var unwrappedEnvelope = false
    val fullMatch = ORBIT_SYSTEM_FULL_REGEX.matchEntire(text)
    if (fullMatch != null) {
        text = unescapeBasicXml(fullMatch.groupValues[1]).trim()
        unwrappedEnvelope = true
    } else if (text.startsWith("<orbit-system", ignoreCase = true)) {
        text = unescapeBasicXml(
            text.replaceFirst(ORBIT_SYSTEM_OPEN_REGEX, "")
                .replaceFirst(ORBIT_SYSTEM_CLOSE_REGEX, "")
        ).trim()
        unwrappedEnvelope = true
    }

    if (unwrappedEnvelope || text.startsWith("<orbit-fleet-", ignoreCase = true)) {
        text = text.replace(ORBIT_FLEET_NOISE_REGEX, "").trim()
    }
    if (text.startsWith("<WORKFLOW_INSTRUCTION", ignoreCase = true)) {
        text = text.replace(LEGACY_WORKFLOW_BLOCK_REGEX, "").trim()
    }
    if (startsWithOrbitProtocolEnvelope(text)) {
        return ""
    }
    return text
}

/**
 * Scheme B prompt classification:
 * - Provider-native subagent transcripts always render `UserPrompt` with outside top-right
 *   source provenance via [DelegatedDirectiveCard] (reusing [StagePromptBubbleRow]).
 * - Legacy managed child subagent sessions render only their opening `turnIndex == 0` prompt
 *   (when it carries no attachment `badges` and `parentAgentId` is non-blank) with provenance;
 *   real human follow-ups stay plain right-aligned user prompt bubbles with no source label.
 */
internal fun shouldRenderUserPromptAsDelegatedDirective(
    isProviderSubagent: Boolean,
    turnIndex: UInt,
    hasBadges: Boolean,
    parentAgentId: String?,
): Boolean {
    if (isProviderSubagent) return true
    return turnIndex == 0u && !hasBadges && !parentAgentId.isNullOrBlank()
}

/**
 * "Silent when normal" delivery status filter:
 * hides routine `DISPATCHED` and `SETTLED` statuses, surfacing only `QUEUED` and `DROPPED`.
 */
internal fun visibleAgentMessageDeliveryStatus(
    status: FfiAgentMessageDeliveryStatus?,
): FfiAgentMessageDeliveryStatus? = when (status) {
    FfiAgentMessageDeliveryStatus.QUEUED,
    FfiAgentMessageDeliveryStatus.DROPPED -> status
    FfiAgentMessageDeliveryStatus.DISPATCHED,
    FfiAgentMessageDeliveryStatus.SETTLED,
    null -> null
}

private fun extractFirstRichBlockText(blocks: List<FfiRichBlock>): String =
    when (val firstBlock = blocks.firstOrNull()) {
        is FfiRichBlock.Paragraph -> firstBlock.spans.firstOrNull()?.text.orEmpty()
        is FfiRichBlock.Heading -> firstBlock.spans.firstOrNull()?.text.orEmpty()
        is FfiRichBlock.BlockQuote -> firstBlock.spans.firstOrNull()?.text.orEmpty()
        is FfiRichBlock.ListItem -> firstBlock.spans.firstOrNull()?.text.orEmpty()
        else -> ""
    }

internal fun resolveUserPromptCleanBody(prompt: FfiTimelineItem.UserPrompt): Pair<String, String?> =
    if (prompt.displayText.isNotEmpty() ||
        prompt.slashDirective != null ||
        prompt.inferredBadges.isNotEmpty() ||
        startsWithOrbitProtocolEnvelope(prompt.text)
    ) {
        prompt.displayText to prompt.slashDirective
    } else {
        cleanLegacyPromptText(prompt.text)
    }

internal fun canRenderAgentMessageBlocks(message: FfiTimelineItem.AgentMessage): Boolean {
    if (message.blocks.isEmpty()) return false
    val cleanBody = message.cleanText
    if (cleanBody == null || cleanBody.trim() == message.text.trim()) return true
    if (message.kind == FfiAgentMessageKind.DIRECT_MESSAGE && message.permissionContext == null) {
        return !startsWithOrbitProtocolEnvelope(extractFirstRichBlockText(message.blocks))
    }
    return false
}

internal fun isBareCompactionPrompt(prompt: FfiTimelineItem.UserPrompt): Boolean {
    val cleaned = prompt.displayText.trim().ifEmpty { cleanLegacyPromptText(prompt.text).first }
    val hasCompactBadge =
        prompt.slashDirective.equals("/compact", ignoreCase = true) ||
            prompt.badges.any { it.kind == "slash" && it.label.equals("/compact", ignoreCase = true) }
    if (hasCompactBadge && cleaned.isEmpty()) return true
    return prompt.text.trim().equals("/compact", ignoreCase = true)
}

private val LEGACY_WORKFLOW_BLOCK_REGEX = Regex(
    """<WORKFLOW_INSTRUCTION[^>]*>[\s\S]*?</WORKFLOW_INSTRUCTION>\s*""",
    RegexOption.IGNORE_CASE,
)
private val LEADING_SLASH_REGEX = Regex("""^/(plan|review|compact)(?:\s+([\s\S]*))?$""", RegexOption.IGNORE_CASE)
private val LEGACY_PARAGRAPH_SPLIT_REGEX = Regex("""\n\n(?![`>-])""")
private val LEGACY_PROMPT_MARKERS = listOf(
    "Attached image file:",
    "Referenced workspace files:",
    "Working Tree Diff:",
    "Staged Diff:",
    "Active terminal output:",
    "Reference `",
    "Quoted diff lines:",
    "Quoted assistant context:",
)

internal fun cleanLegacyPromptText(rawText: String): Pair<String, String?> {
    var working = rawText.replace(LEGACY_WORKFLOW_BLOCK_REGEX, "").trim()

    if (LEGACY_PROMPT_MARKERS.any { working.startsWith(it) } && working.contains("\n\n")) {
        val userTagStart = working.indexOf("<USER_REQUEST>")
        working = if (userTagStart >= 0) {
            working.substring(userTagStart)
                .removePrefix("<USER_REQUEST>")
                .removeSuffix("</USER_REQUEST>")
                .trim()
        } else {
            val segments = working.split(LEGACY_PARAGRAPH_SPLIT_REGEX)
            segments.lastOrNull { seg ->
                val s = seg.trim()
                s.isNotEmpty() && LEGACY_PROMPT_MARKERS.none { s.startsWith(it) } && !s.startsWith("```")
            }?.trim().orEmpty()
        }
    }

    val match = LEADING_SLASH_REGEX.matchEntire(working)
    return if (match != null) {
        val slash = "/${match.groupValues[1].lowercase()}"
        val body = match.groupValues[2].trim()
        body to slash
    } else {
        working to null
    }
}

@DrawableRes
internal fun semanticLucideFileIcon(fileNameOrPath: String): Int {
    val lower = fileNameOrPath.substringAfterLast('/').lowercase()
    return when {
        lower.endsWith(".png") || lower.endsWith(".jpg") || lower.endsWith(".jpeg") ||
            lower.endsWith(".webp") || lower.endsWith(".gif") || lower.endsWith(".svg") -> OrbitLucideIcons.FileImage
        lower.endsWith(".json") || lower.endsWith(".jsonc") -> OrbitLucideIcons.FileJson2
        lower.endsWith(".lock") || lower.endsWith(".env") || lower.startsWith(".env") -> OrbitLucideIcons.FileLock2
        lower.endsWith(".sh") || lower.endsWith(".bash") || lower.endsWith(".zsh") -> OrbitLucideIcons.FileTerminal
        lower.endsWith(".toml") || lower.endsWith(".yaml") || lower.endsWith(".yml") ||
            lower.endsWith(".ini") || lower.endsWith(".gradle") || lower.endsWith(".kts") -> OrbitLucideIcons.FileCog
        lower.endsWith(".diff") || lower.endsWith(".patch") -> OrbitLucideIcons.FileDiff
        lower.endsWith(".md") || lower.endsWith(".txt") || lower.endsWith(".rst") -> OrbitLucideIcons.FileText
        lower.endsWith(".rs") || lower.endsWith(".kt") || lower.endsWith(".java") ||
            lower.endsWith(".swift") || lower.endsWith(".ts") || lower.endsWith(".tsx") ||
            lower.endsWith(".js") || lower.endsWith(".jsx") || lower.endsWith(".ets") ||
            lower.endsWith(".py") || lower.endsWith(".go") || lower.endsWith(".c") ||
            lower.endsWith(".cpp") || lower.endsWith(".h") || lower.endsWith(".xml") ||
            lower.endsWith(".html") || lower.endsWith(".css") -> OrbitLucideIcons.FileCode2
        else -> OrbitLucideIcons.File
    }
}

@DrawableRes
private fun semanticLucideStepIcon(
    kind: FfiToolStepKind?,
    target: String,
): Int = when (kind) {
    FfiToolStepKind.FILE_READ -> semanticLucideFileIcon(OrbitFormatters.shortPath(target))
    FfiToolStepKind.FILE_CREATE -> OrbitLucideIcons.FilePlus2
    FfiToolStepKind.FILE_EDIT -> OrbitLucideIcons.FilePenLine
    FfiToolStepKind.SHELL -> OrbitLucideIcons.Terminal
    FfiToolStepKind.SEARCH -> {
        val lower = target.lowercase()
        if (lower.startsWith("http://") || lower.startsWith("https://") || lower.contains("web")) {
            OrbitLucideIcons.Globe
        } else {
            OrbitLucideIcons.Search
        }
    }
    FfiToolStepKind.SUBAGENT -> OrbitLucideIcons.Bot
    FfiToolStepKind.GENERIC, null -> OrbitLucideIcons.Wrench
}

private val OrbitCompactIconRipple = ripple(bounded = true)

/**
 * Draws the `1.dp` vertical step hairline in O(1) without `IntrinsicSize.Min`, avoiding
 * double-measure passes and `SubcomposeLayout` intrinsic-measurement crashes on inline diagrams.
 */
private fun Modifier.orbitHairlineStepRail(hairlineColor: Color): Modifier = this
    .drawBehind {
        val strokePx = 1.dp.toPx()
        val insetX = 6.dp.toPx() + strokePx * 0.5f
        val x = if (layoutDirection == LayoutDirection.Rtl) size.width - insetX else insetX
        drawLine(
            color = hairlineColor,
            start = Offset(x, 0f),
            end = Offset(x, size.height),
            strokeWidth = strokePx,
        )
    }
    .padding(start = 19.dp) // 6.dp inset + 1.dp rail + 12.dp (OrbitSpacing.md) gap

/**
 * Compact circular action button pairing a calm `32.dp` visual ripple circle inside a full
 * `48.dp` Material 3 hit container with merged `Role.Button` semantics.
 */
@Composable
private fun OrbitCompactIconAction(
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    visualSize: Dp = 32.dp,
    hitSize: Dp = OrbitSpacing.touchTarget,
    hapticTier: OrbitHapticTier = OrbitHapticTier.ACTION,
    enabled: Boolean = true,
    stateDescription: String? = null,
    content: @Composable () -> Unit,
) {
    val haptics = rememberOrbitHaptics()
    val interactionSource = remember { MutableInteractionSource() }
    Box(
        modifier = modifier
            .size(hitSize)
            .semantics(mergeDescendants = true) {
                this.contentDescription = contentDescription
                if (stateDescription != null) {
                    this.stateDescription = stateDescription
                }
            }
            .clickable(
                interactionSource = interactionSource,
                indication = null,
                enabled = enabled,
                role = Role.Button,
                onClick = {
                    haptics.perform(hapticTier)
                    onClick()
                },
            ),
        contentAlignment = Alignment.Center,
    ) {
        Box(
            modifier = Modifier
                .size(visualSize)
                .clip(CircleShape)
                .indication(interactionSource, OrbitCompactIconRipple),
            contentAlignment = Alignment.Center,
        ) {
            content()
        }
    }
}

/**
 * Disclosure chevron deferring rotation reads to the draw/layer phase (`graphicsLayer`)
 * using [OrbitMotion.uiSpec] with reduced-motion compliance (zero parent recomposition per frame).
 */
@Composable
private fun OrbitDisclosureChevron(
    expanded: Boolean,
    tint: Color,
    modifier: Modifier = Modifier,
    size: Dp = 14.dp,
    label: String = "disclosure_chevron",
) {
    val reducedMotion = rememberReducedMotion()
    val rotationState = animateFloatAsState(
        targetValue = if (expanded) 90f else 0f,
        animationSpec = OrbitMotion.uiSpec(reducedMotion),
        label = label,
    )
    OrbitLucideIcon(
        iconRes = OrbitLucideIcons.ChevronRight,
        contentDescription = null,
        tint = tint,
        size = size,
        modifier = modifier.graphicsLayer {
            rotationZ = rotationState.value
        },
    )
}

private fun disclosureStateText(expanded: Boolean): String =
    if (expanded) "Expanded" else "Collapsed"

@Composable
internal fun StageCompactionDividerRow(
    label: String,
    isLive: Boolean = false,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    if (isLive) {
        Row(
            modifier = modifier
                .fillMaxWidth()
                .padding(vertical = 4.dp),
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            BreathingDot(color = colors.fgSecondary)
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.FoldVertical,
                contentDescription = null,
                tint = colors.fgSecondary,
                size = 13.dp,
            )
            Text(
                text = stringResource(R.string.context_occupancy_compact_started_toast),
                style = typography.subheadTabular,
                color = colors.fgSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        return
    }
    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(vertical = OrbitSpacing.xs),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        HorizontalDivider(
            modifier = Modifier.weight(1f),
            thickness = OrbitSpacing.hairline,
            color = colors.hairline,
        )
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.FoldVertical,
                contentDescription = null,
                tint = colors.fgMuted,
                size = 13.dp,
            )
            Text(
                text = label.ifBlank { stringResource(R.string.stage_w1_context_compacted) },
                style = typography.meta,
                color = colors.fgMuted,
            )
        }
        HorizontalDivider(
            modifier = Modifier.weight(1f),
            thickness = OrbitSpacing.hairline,
            color = colors.hairline,
        )
    }
}

@Composable
internal fun StageWakeupDividerRow(
    label: String,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(vertical = OrbitSpacing.xs),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        HorizontalDivider(
            modifier = Modifier.weight(1f),
            thickness = OrbitSpacing.hairline,
            color = colors.hairline,
        )
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.RotateCw,
                contentDescription = null,
                tint = colors.fgMuted,
                size = 12.dp,
            )
            Text(
                text = label,
                style = typography.meta,
                color = colors.fgMuted,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        HorizontalDivider(
            modifier = Modifier.weight(1f),
            thickness = OrbitSpacing.hairline,
            color = colors.hairline,
        )
    }
}

@Composable
internal fun StageWorkingRow(
    label: String,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        BreathingDot(color = colors.primary)
        Text(
            text = label.ifBlank { stringResource(R.string.stage_w1_working) },
            style = typography.subheadTabular,
            color = colors.fgSecondary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

/**
 * Optional outside top-right provenance metadata for delegated / subagent / inter-agent messages
 * rendered inside the unified right-aligned [StagePromptBubbleRow] (`Scheme B`).
 */
@Immutable
internal data class PromptBubbleProvenance(
    val sourceTitle: String? = null,
    val sourceAgentId: String? = null,
    val sourceHostId: String? = null,
    val currentAgentId: String? = null,
    val deliveryStatus: FfiAgentMessageDeliveryStatus? = null,
    val onOpenSourceAgent: ((hostId: String, agentId: String) -> Unit)? = null,
)

@Composable
private fun PromptBubbleProvenanceRow(
    provenance: PromptBubbleProvenance,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()

    val cleanSourceTitle = provenance.sourceTitle?.trim().orEmpty()
    val cleanSourceAgentId = provenance.sourceAgentId?.trim()?.takeIf { it.isNotEmpty() }
    val cleanSourceHostId = provenance.sourceHostId?.trim()?.takeIf { it.isNotEmpty() }
    val cleanCurrentAgentId = provenance.currentAgentId?.trim()?.takeIf { it.isNotEmpty() }
    val openSource = provenance.onOpenSourceAgent
    val visibleStatus = visibleAgentMessageDeliveryStatus(provenance.deliveryStatus)
    val isDropped = visibleStatus == FfiAgentMessageDeliveryStatus.DROPPED
    val canOpenSource = cleanSourceAgentId != null &&
        cleanSourceHostId != null &&
        cleanSourceAgentId != cleanCurrentAgentId &&
        openSource != null

    val sourceLabel = if (cleanSourceTitle.isNotEmpty()) {
        stringResource(R.string.stage_w1_from_source, cleanSourceTitle)
    } else {
        stringResource(R.string.stage_delegated_directive)
    }

    Row(
        modifier = modifier
            .widthIn(max = 320.dp)
            .padding(end = 6.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.End),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Row(
            modifier = Modifier
                .weight(1f, fill = false)
                .then(
                    if (canOpenSource) {
                        Modifier
                            .clip(RoundedCornerShape(6.dp))
                            .clickable(role = Role.Button) {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                openSource.invoke(cleanSourceHostId, cleanSourceAgentId)
                            }
                            .padding(horizontal = 4.dp, vertical = 2.dp)
                    } else {
                        Modifier.padding(horizontal = 2.dp, vertical = 2.dp)
                    }
                ),
            horizontalArrangement = Arrangement.spacedBy(4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            OrbitLucideIcon(
                iconRes = if (isDropped) {
                    OrbitLucideIcons.TriangleAlert
                } else {
                    OrbitLucideIcons.MessageSquareText
                },
                contentDescription = null,
                tint = if (isDropped) colors.dangerRemoved else colors.fgMuted,
                size = 11.dp,
            )
            Text(
                text = sourceLabel,
                style = typography.metaMedium,
                color = colors.fgMuted,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f, fill = false),
            )
            if (canOpenSource) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.ArrowUpRight,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 11.dp,
                )
            }
        }

        if (visibleStatus != null) {
            val statusLabelRes = when (visibleStatus) {
                FfiAgentMessageDeliveryStatus.QUEUED -> R.string.stage_delivery_queued
                FfiAgentMessageDeliveryStatus.DROPPED -> R.string.stage_delivery_dropped
                FfiAgentMessageDeliveryStatus.DISPATCHED,
                FfiAgentMessageDeliveryStatus.SETTLED -> null
            }
            if (statusLabelRes != null) {
                Text(
                    text = stringResource(statusLabelRes),
                    style = typography.metaMedium,
                    color = if (isDropped) colors.dangerRemoved else colors.warning,
                    maxLines = 1,
                    softWrap = false,
                )
            }
        }
    }
}

/**
 * User prompt bubble (also reused by [DelegatedDirectiveCard] with optional outside top-right
 * [provenance] under `Scheme B`):
 * - Optional quiet right-aligned source provenance row directly ABOVE the bubble
 * - Right-aligned 56dp thumbnail gallery strip ABOVE the bubble (`H-16`)
 * - Clickable file context badges (`H-14`)
 * - 8-line fold + bottom fade + Show more / Show less
 * - Quiet right-aligned action bar BELOW the bubble: Timestamp + Copy + Undo/Rewind (`H-15`,
 *   always suppressed when [provenance] is non-null)
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun StagePromptBubbleRow(
    prompt: FfiTimelineItem.UserPrompt,
    anchorSeq: ULong,
    hostId: String,
    activeCwd: String,
    store: OrbitAndroidStore?,
    showRewindAction: Boolean,
    provenance: PromptBubbleProvenance? = null,
    onOpenImageGallery: ((items: List<PromptGalleryItem>, initialIndex: Int) -> Unit)? = null,
    onOpenFileBadge: ((path: String) -> Unit)? = null,
    onCopyPrompt: ((String) -> Unit)? = null,
    onRequestRewind: ((seq: ULong, promptText: String) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = rememberOrbitHaptics()
    val stageLinkHandler = LocalStageLinkHandler.current

    val effectiveBadges = remember(prompt.badges, prompt.inferredBadges) {
        prompt.badges.ifEmpty { prompt.inferredBadges }
    }
    val (cleanBody, inferredSlash) = remember(
        prompt.text,
        prompt.displayText,
        prompt.slashDirective,
        prompt.inferredBadges,
    ) {
        resolveUserPromptCleanBody(prompt)
    }
    val slashLabel = remember(effectiveBadges, inferredSlash) {
        effectiveBadges.firstOrNull { it.kind == "slash" }?.label ?: inferredSlash
    }
    val imageBadges = remember(effectiveBadges) {
        effectiveBadges.filter { it.kind == "image" && !it.path.isNullOrBlank() }
    }
    val contextBadges = remember(effectiveBadges) {
        effectiveBadges.filterNot {
            it.kind == "slash" || (it.kind == "image" && !it.path.isNullOrBlank())
        }
    }
    val galleryItems = remember(imageBadges) {
        imageBadges.map { badge ->
            PromptGalleryItem(
                label = badge.label,
                path = badge.path.orEmpty().trim(),
            )
        }
    }

    var expanded by rememberSaveable(prompt.messageId) { mutableStateOf(false) }
    var exceedsMaxLines by remember(prompt.messageId, cleanBody) {
        mutableStateOf(cleanBody.lines().size > 8)
    }
    var copied by remember(prompt.messageId) { mutableStateOf(false) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500L)
            copied = false
        }
    }

    val bubbleShape = RoundedCornerShape(20.dp)
    val hairlineColor = colors.borderDefault
    val timestampSecs = (prompt.timestampMs ?: 0L) / 1000L
    val relTime = remember(timestampSecs) {
        if (timestampSecs > 0L) OrbitFormatters.relativeTimeLabel(timestampSecs) else ""
    }
    val copyPayload = remember(slashLabel, cleanBody) {
        listOfNotNull(slashLabel, cleanBody.takeIf { it.isNotEmpty() }).joinToString(" ").trim()
    }

    val hasVisibleContent = cleanBody.isNotEmpty() ||
        slashLabel != null ||
        imageBadges.isNotEmpty() ||
        contextBadges.isNotEmpty()
    if (provenance != null && !hasVisibleContent) return

    Column(
        modifier = modifier.fillMaxWidth(),
        horizontalAlignment = Alignment.End,
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        // 0. Quiet outside top-right provenance row for delegated/subagent messages (`Scheme B`)
        if (provenance != null) {
            PromptBubbleProvenanceRow(provenance = provenance)
        }

        // 1. Prompt image thumbnails ABOVE bubble (`H-16`)
        if (imageBadges.isNotEmpty()) {
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs, Alignment.End),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                modifier = Modifier.widthIn(max = 320.dp),
            ) {
                imageBadges.forEachIndexed { idx, badge ->
                    OrbitPromptImageThumb(
                        badge = badge,
                        hostId = hostId,
                        cwd = activeCwd,
                        store = store,
                        onClick = {
                            onOpenImageGallery?.invoke(galleryItems, idx)
                        },
                    )
                }
            }
        }

        // 2. Prompt Bubble Surface
        if (cleanBody.isNotEmpty() || slashLabel != null || contextBadges.isNotEmpty()) {
            Surface(
                shape = bubbleShape,
                color = colors.elevated,
                tonalElevation = 0.dp,
                shadowElevation = 1.dp,
                modifier = Modifier
                    .widthIn(max = 320.dp)
                    .border(OrbitSpacing.hairline, hairlineColor, bubbleShape),
            ) {
                Column(
                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    if (contextBadges.isNotEmpty()) {
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                        ) {
                            contextBadges.forEach { badge ->
                                val fileTarget = if (badge.kind in setOf("file", "video", "audio", "pdf")) {
                                    badge.path?.takeIf { it.isNotBlank() }
                                        ?: badge.label.removePrefix("@").trim().takeIf { it.isNotEmpty() }
                                } else {
                                    null
                                }
                                PromptBadgePill(
                                    badge = badge,
                                    onClick = fileTarget?.let { targetPath ->
                                        {
                                            if (onOpenFileBadge != null) {
                                                onOpenFileBadge(targetPath)
                                            } else {
                                                stageLinkHandler?.invoke(targetPath)
                                            }
                                        }
                                    },
                                )
                            }
                        }
                    }

                    if (cleanBody.isNotEmpty() || slashLabel != null) {
                        Box {
                            SelectionContainer {
                                Row(
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    verticalAlignment = Alignment.Top,
                                ) {
                                    if (slashLabel != null) {
                                        Text(
                                            text = slashLabel,
                                            style = typography.codeMedium,
                                            color = colors.fgPrimary,
                                            modifier = Modifier
                                                .padding(top = 1.dp)
                                                .background(colors.subtleFill, RoundedCornerShape(6.dp))
                                                .border(OrbitSpacing.hairline, colors.hairline, RoundedCornerShape(6.dp))
                                                .padding(horizontal = 6.dp, vertical = 1.dp),
                                        )
                                    }
                                    if (cleanBody.isNotEmpty()) {
                                        Text(
                                            text = cleanBody,
                                            style = typography.body,
                                            color = colors.fgPrimary,
                                            maxLines = if (expanded) Int.MAX_VALUE else 8,
                                            overflow = TextOverflow.Clip,
                                            onTextLayout = { result ->
                                                if (!expanded && (result.hasVisualOverflow || result.lineCount > 8)) {
                                                    exceedsMaxLines = true
                                                }
                                            },
                                        )
                                    }
                                }
                            }

                            if (exceedsMaxLines && !expanded) {
                                Box(
                                    modifier = Modifier
                                        .align(Alignment.BottomCenter)
                                        .fillMaxWidth()
                                        .height(22.dp)
                                        .background(
                                            Brush.verticalGradient(
                                                listOf(Color.Transparent, colors.elevated)
                                            )
                                        )
                                )
                            }
                        }
                    }

                    if (exceedsMaxLines) {
                        val toggleLabel = stringResource(
                            if (expanded) R.string.stage_w1_show_less else R.string.stage_w1_show_more
                        )
                        Box(
                            modifier = Modifier
                                .minimumInteractiveComponentSize()
                                .clip(RoundedCornerShape(6.dp))
                                .semantics(mergeDescendants = true) {
                                    stateDescription = disclosureStateText(expanded)
                                }
                                .clickable(role = Role.Button) {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    expanded = !expanded
                                }
                                .heightIn(min = 36.dp)
                                .padding(horizontal = 4.dp, vertical = 6.dp),
                            contentAlignment = Alignment.CenterStart,
                        ) {
                            Text(
                                text = toggleLabel,
                                style = typography.metaMedium,
                                color = colors.fgSecondary,
                            )
                        }
                    }
                }
            }
        }

        // 3. Quiet right-aligned metadata & action bar BELOW bubble: Timestamp + Copy + Undo (`H-15`)
        val canCopy = copyPayload.isNotEmpty()
        val canRewind = showRewindAction && provenance == null && anchorSeq > 0uL && onRequestRewind != null
        if (relTime.isNotEmpty() || canCopy || canRewind) {
            Row(
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (relTime.isNotEmpty()) {
                    Text(
                        text = relTime,
                        style = typography.meta,
                        color = colors.fgMuted,
                        modifier = Modifier.padding(end = 2.dp),
                    )
                }
                if (canCopy) {
                    OrbitCompactIconAction(
                        contentDescription = stringResource(
                            if (copied) R.string.nav_copied else R.string.nav_copy
                        ),
                        onClick = {
                            if (onCopyPrompt != null) {
                                onCopyPrompt(copyPayload)
                            } else {
                                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                cm?.setPrimaryClip(ClipData.newPlainText("user_prompt", copyPayload))
                            }
                            copied = true
                        },
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                            contentDescription = null,
                            tint = if (copied) colors.directAdded else colors.fgMuted,
                            size = 14.dp,
                        )
                    }
                }
                if (canRewind) {
                    OrbitCompactIconAction(
                        contentDescription = stringResource(R.string.stage_w1_undo_to_here),
                        hapticTier = OrbitHapticTier.WARNING,
                        onClick = {
                            onRequestRewind?.invoke(anchorSeq, copyPayload)
                        },
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Undo2,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 14.dp,
                        )
                    }
                }
            }
        }
    }
}

/**
 * Canonical delegated / subagent / inter-agent prompt renderer (`Scheme B`):
 * directly reuses [StagePromptBubbleRow] (identical right-aligned elevated white bubble, border,
 * shadow, typography, 8-line fold, copy action, optional timestamp, and Undo/Rewind suppressed)
 * with a quiet outside top-right provenance row (`From {source}`).
 */
@Composable
internal fun DelegatedDirectiveCard(
    stableKey: String,
    bodyText: String,
    sourceTitle: String? = null,
    sourceAgentId: String? = null,
    sourceHostId: String? = null,
    currentAgentId: String? = null,
    deliveryStatus: FfiAgentMessageDeliveryStatus? = null,
    timestampMs: Long? = null,
    onOpenSourceAgent: ((hostId: String, agentId: String) -> Unit)? = null,
    onCopyPrompt: ((String) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val cleanedBody = remember(bodyText) { cleanDelegatedDirectiveText(bodyText) }
    if (cleanedBody.isEmpty()) return

    val syntheticPrompt = remember(stableKey, cleanedBody, timestampMs) {
        FfiTimelineItem.UserPrompt(
            seq = 0uL,
            messageId = stableKey,
            text = cleanedBody,
            displayText = cleanedBody,
            slashDirective = null,
            badges = emptyList(),
            inferredBadges = emptyList(),
            blocks = emptyList(),
            timestampMs = timestampMs,
        )
    }
    StagePromptBubbleRow(
        prompt = syntheticPrompt,
        anchorSeq = 0uL,
        hostId = "",
        activeCwd = "",
        store = null,
        showRewindAction = false,
        provenance = PromptBubbleProvenance(
            sourceTitle = sourceTitle,
            sourceAgentId = sourceAgentId,
            sourceHostId = sourceHostId,
            currentAgentId = currentAgentId,
            deliveryStatus = deliveryStatus,
            onOpenSourceAgent = onOpenSourceAgent,
        ),
        onCopyPrompt = onCopyPrompt,
        onRequestRewind = null,
        modifier = modifier,
    )
}

/**
 * Incoming inter-agent / Personal Agent direct message adapter for [DelegatedDirectiveCard].
 */
@Composable
internal fun DelegatedPromptBubbleRow(
    message: FfiTimelineItem.AgentMessage,
    onOpenSourceAgent: ((hostId: String, agentId: String) -> Unit)? = null,
    currentHostId: String? = null,
    currentAgentId: String? = null,
    onCopyPrompt: ((String) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val sourceTitle = (message.displaySourceTitle ?: message.sourceTitle)?.trim()?.takeIf { it.isNotEmpty() }
    val sourceAgentId = (message.displaySourceAgentId ?: message.sourceAgentId)?.takeIf { it.isNotBlank() }
    val targetHostId = (message.displaySourceHostId ?: message.sourceHostId)?.takeIf { it.isNotBlank() } ?: currentHostId
    val resolvedBody = message.cleanText ?: message.text
    DelegatedDirectiveCard(
        stableKey = message.messageId.ifBlank { "agent_msg:${message.seq}" },
        bodyText = resolvedBody,
        sourceTitle = sourceTitle,
        sourceAgentId = sourceAgentId,
        sourceHostId = targetHostId,
        currentAgentId = currentAgentId,
        deliveryStatus = message.deliveryStatus,
        timestampMs = message.timestampMs,
        onOpenSourceAgent = onOpenSourceAgent,
        onCopyPrompt = onCopyPrompt,
        modifier = modifier,
    )
}

/**
 * Provider-native subagent or legacy managed child opening `UserPrompt` adapter (`Scheme B`),
 * routing plain text prompts through [DelegatedDirectiveCard] and badge/slash-bearing prompts
 * through [StagePromptBubbleRow] with `showRewindAction = false` and identical provenance.
 */
@Composable
internal fun DelegatedUserPromptRow(
    prompt: FfiTimelineItem.UserPrompt,
    hostId: String,
    activeCwd: String,
    store: OrbitAndroidStore?,
    sourceTitle: String?,
    sourceAgentId: String?,
    sourceHostId: String?,
    currentAgentId: String?,
    onOpenImageGallery: ((items: List<PromptGalleryItem>, initialIndex: Int) -> Unit)? = null,
    onOpenFileBadge: ((path: String) -> Unit)? = null,
    onCopyPrompt: ((String) -> Unit)? = null,
    onOpenSourceAgent: ((hostId: String, agentId: String) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val (rawCleanBody, slashDirective) = remember(
        prompt.text,
        prompt.displayText,
        prompt.slashDirective,
        prompt.inferredBadges,
    ) {
        resolveUserPromptCleanBody(prompt)
    }
    val cleanedBody = remember(rawCleanBody, slashDirective, prompt.inferredBadges, prompt.text) {
        val candidate = if (rawCleanBody.isNotBlank() ||
            slashDirective != null ||
            prompt.inferredBadges.isNotEmpty()
        ) {
            rawCleanBody
        } else {
            prompt.text
        }
        cleanDelegatedDirectiveText(candidate)
    }
    val effectiveBadges = remember(prompt.badges, prompt.inferredBadges) {
        prompt.badges.ifEmpty { prompt.inferredBadges }
    }
    if (cleanedBody.isEmpty() && slashDirective == null && effectiveBadges.isEmpty()) return

    val stableKey = prompt.messageId.ifBlank { "prompt:${prompt.seq}" }
    if (effectiveBadges.isEmpty() && slashDirective == null) {
        DelegatedDirectiveCard(
            stableKey = stableKey,
            bodyText = cleanedBody,
            sourceTitle = sourceTitle,
            sourceAgentId = sourceAgentId,
            sourceHostId = sourceHostId,
            currentAgentId = currentAgentId,
            timestampMs = prompt.timestampMs,
            onOpenSourceAgent = onOpenSourceAgent,
            onCopyPrompt = onCopyPrompt,
            modifier = modifier,
        )
    } else {
        val normalizedPrompt = remember(prompt, stableKey, cleanedBody, slashDirective) {
            prompt.copy(
                messageId = stableKey,
                text = cleanedBody,
                displayText = cleanedBody,
                slashDirective = slashDirective,
            )
        }
        StagePromptBubbleRow(
            prompt = normalizedPrompt,
            anchorSeq = 0uL,
            hostId = hostId,
            activeCwd = activeCwd,
            store = store,
            showRewindAction = false,
            provenance = PromptBubbleProvenance(
                sourceTitle = sourceTitle,
                sourceAgentId = sourceAgentId,
                sourceHostId = sourceHostId,
                currentAgentId = currentAgentId,
                onOpenSourceAgent = onOpenSourceAgent,
            ),
            onOpenImageGallery = onOpenImageGallery,
            onOpenFileBadge = onOpenFileBadge,
            onCopyPrompt = onCopyPrompt,
            onRequestRewind = null,
            modifier = modifier,
        )
    }
}

/**
 * Confirmation dialog for Prompt Undo/Rewind (`H-15`):
 * fetches `store.previewRewindAgentParity`, shows affected workspace files + conflict warnings,
 * and lets the user choose `Undo messages` or `Undo & restore files`, restoring the original
 * prompt text into Composer.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun RewindConfirmationDialog(
    hostId: String,
    agentId: String,
    toSeq: ULong,
    promptText: String,
    activeCwd: String,
    store: OrbitAndroidStore,
    onDismiss: () -> Unit,
    onRewound: (restoredPrompt: String, restoredFilesCount: UInt) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val scope = rememberCoroutineScope()

    var preview by remember(hostId, agentId, toSeq) { mutableStateOf<FfiRewindPreview?>(null) }
    var loadingPreview by remember(hostId, agentId, toSeq) { mutableStateOf(true) }
    var previewError by remember(hostId, agentId, toSeq) { mutableStateOf<String?>(null) }
    var executing by remember { mutableStateOf(false) }

    LaunchedEffect(hostId, agentId, toSeq) {
        loadingPreview = true
        previewError = null
        when (val res = store.previewRewindAgentParity(hostId = hostId, agentId = agentId, toSeq = toSeq)) {
            is OrbitScopedOutcome.Success -> {
                preview = res.value
                loadingPreview = false
            }
            is OrbitScopedOutcome.Failure -> {
                previewError = res.message
                loadingPreview = false
            }
            OrbitScopedOutcome.Stale -> {
                loadingPreview = false
                onDismiss()
            }
        }
    }

    fun executeRewind(restoreFiles: Boolean) {
        if (executing) return
        executing = true
        scope.launch {
            when (
                val res = store.rewindAgentParity(
                    hostId = hostId,
                    agentId = agentId,
                    toBeforeSeq = toSeq,
                    restoreFiles = restoreFiles,
                )
            ) {
                is OrbitScopedOutcome.Success -> {
                    val restoredPrompt = res.value.restoredPrompt?.takeIf { it.isNotBlank() } ?: promptText
                    onRewound(restoredPrompt, res.value.restoredFiles)
                }
                is OrbitScopedOutcome.Failure -> {
                    previewError = res.message
                    executing = false
                }
                OrbitScopedOutcome.Stale -> {
                    onDismiss()
                }
            }
        }
    }

    val affectedFiles = preview?.files.orEmpty()
    val externalConflicts = preview?.externalConflicts.orEmpty()

    AlertDialog(
        onDismissRequest = { if (!executing) onDismiss() },
        containerColor = colors.elevated,
        titleContentColor = colors.fgPrimary,
        textContentColor = colors.fgSecondary,
        title = {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Undo2,
                    contentDescription = null,
                    tint = colors.fgPrimary,
                    size = 18.dp,
                )
                Text(
                    text = stringResource(R.string.stage_w1_rewind_title),
                    style = typography.bodySemiBold,
                    color = colors.fgPrimary,
                )
            }
        },
        text = {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(max = 320.dp)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Text(
                    text = stringResource(R.string.stage_w1_rewind_message),
                    style = typography.subhead,
                    color = colors.fgSecondary,
                )

                if (loadingPreview) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                        modifier = Modifier.padding(vertical = OrbitSpacing.xs),
                    ) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(16.dp),
                            strokeWidth = 2.dp,
                            color = colors.primary,
                        )
                        Text(
                            text = stringResource(R.string.stage_w1_rewind_preview_loading),
                            style = typography.meta,
                            color = colors.fgMuted,
                        )
                    }
                } else {
                    previewError?.let { err ->
                        Text(
                            text = err,
                            style = typography.meta,
                            color = colors.dangerRemoved,
                        )
                    }

                    if (affectedFiles.isNotEmpty()) {
                        Text(
                            text = stringResource(R.string.stage_w1_rewind_files_header, affectedFiles.size),
                            style = typography.metaMedium,
                            color = colors.fgPrimary,
                        )
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(10.dp))
                                .background(colors.code)
                                .border(OrbitSpacing.hairline, colors.hairline, RoundedCornerShape(10.dp))
                                .padding(OrbitSpacing.sm),
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            affectedFiles.take(12).forEach { file ->
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = semanticLucideFileIcon(file.path),
                                        contentDescription = null,
                                        tint = if (file.hasExternalConflict) colors.warning else colors.fgMuted,
                                        size = 13.dp,
                                    )
                                    Text(
                                        text = OrbitFormatters.stripWorkspacePrefix(file.path, activeCwd),
                                        style = typography.code,
                                        color = colors.fgPrimary,
                                        maxLines = 1,
                                        overflow = TextOverflow.MiddleEllipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                    if (file.additions > 0u) {
                                        Text(
                                            text = "+${file.additions}",
                                            style = typography.meta,
                                            color = colors.directAdded,
                                        )
                                    }
                                    if (file.deletions > 0u) {
                                        Text(
                                            text = "-${file.deletions}",
                                            style = typography.meta,
                                            color = colors.dangerRemoved,
                                        )
                                    }
                                }
                            }
                        }

                        if (externalConflicts.isNotEmpty()) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.TriangleAlert,
                                    contentDescription = null,
                                    tint = colors.warning,
                                    size = 14.dp,
                                )
                                Text(
                                    text = stringResource(
                                        R.string.stage_w1_rewind_external_conflict,
                                        externalConflicts.size,
                                    ),
                                    style = typography.metaMedium,
                                    color = colors.warning,
                                )
                            }
                        }
                    } else if (previewError == null) {
                        Text(
                            text = stringResource(R.string.stage_w1_rewind_no_file_changes),
                            style = typography.meta,
                            color = colors.fgMuted,
                        )
                    }
                }
            }
        },
        dismissButton = {
            TextButton(
                enabled = !executing,
                onClick = onDismiss,
            ) {
                Text(
                    text = stringResource(R.string.nav_cancel),
                    color = colors.fgSecondary,
                )
            }
        },
        confirmButton = {
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs, Alignment.End),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            ) {
                TextButton(
                    enabled = !executing,
                    onClick = { executeRewind(restoreFiles = false) },
                ) {
                    Text(
                        text = stringResource(R.string.stage_w1_rewind_messages_only),
                        color = if (affectedFiles.isNotEmpty()) colors.fgPrimary else colors.primary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                if (affectedFiles.isNotEmpty()) {
                    TextButton(
                        enabled = !executing && !loadingPreview,
                        onClick = { executeRewind(restoreFiles = true) },
                    ) {
                        Text(
                            text = stringResource(R.string.stage_w1_rewind_restore_files),
                            color = colors.dangerRemoved,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        },
    )
}

@Composable
private fun PromptBadgePill(
    badge: FfiPromptBadge,
    onClick: (() -> Unit)? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val iconRes: Int = when (badge.kind) {
        "image" -> OrbitLucideIcons.Image
        "git_diff", "git" -> OrbitLucideIcons.FileDiff
        "terminal" -> OrbitLucideIcons.Terminal
        "quote" -> OrbitLucideIcons.Quote
        "file" -> semanticLucideFileIcon(badge.label.removePrefix("@"))
        else -> OrbitLucideIcons.FileText
    }
    val shape = RoundedCornerShape(7.dp)
    Row(
        modifier = Modifier
            .then(if (onClick != null) Modifier.minimumInteractiveComponentSize() else Modifier)
            .clip(shape)
            .background(colors.subtleFill, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape)
            .then(
                if (onClick != null) {
                    Modifier
                        .clickable(role = Role.Button) {
                            haptics.perform(OrbitHapticTier.ACTION)
                            onClick()
                        }
                        .heightIn(min = 36.dp)
                        .padding(horizontal = 8.dp, vertical = 6.dp)
                } else {
                    Modifier.padding(horizontal = 6.dp, vertical = 3.dp)
                }
            ),
        horizontalArrangement = Arrangement.spacedBy(4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        OrbitLucideIcon(
            iconRes = iconRes,
            contentDescription = null,
            tint = if (onClick != null) colors.primary else colors.fgSecondary,
            size = 12.dp,
        )
        Text(
            text = badge.label,
            style = typography.metaMedium,
            color = if (onClick != null) colors.primary else colors.fgSecondary,
            maxLines = 1,
            overflow = if (badge.kind == "file") TextOverflow.MiddleEllipsis else TextOverflow.Ellipsis,
        )
    }
}

@Composable
internal fun StageTurnFooterRow(
    row: StageDisplayRow.TurnFooter,
    onCopy: (String) -> Unit,
    modifier: Modifier = Modifier,
    canFork: Boolean = false,
    canForkWorktree: Boolean = false,
    onFork: ((upToSeq: ULong?, worktree: Boolean) -> Unit)? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    var copied by remember(row.stableKey) { mutableStateOf(false) }
    var forkMenuExpanded by remember(row.stableKey) { mutableStateOf(false) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500L)
            copied = false
        }
    }

    val timestampSecs = row.completedAtMs / 1000L
    val relTime = remember(timestampSecs) {
        if (timestampSecs > 0L) OrbitFormatters.relativeTimeLabel(timestampSecs) else ""
    }
    val effectiveForkSeq = if (row.isLastTurn) null else row.forkUpToSeq
    val showFork = canFork && onFork != null && (row.isLastTurn || row.forkUpToSeq != null)

    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(top = 2.dp),
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (row.replyText.isNotBlank()) {
            OrbitCompactIconAction(
                contentDescription = stringResource(
                    if (copied) R.string.nav_copied else R.string.nav_copy
                ),
                onClick = {
                    onCopy(row.replyText)
                    copied = true
                },
            ) {
                OrbitLucideIcon(
                    iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                    contentDescription = null,
                    tint = if (copied) colors.directAdded else colors.fgMuted,
                    size = 14.dp,
                )
            }
        }
        if (showFork) {
            Box {
                OrbitCompactIconAction(
                    contentDescription = stringResource(R.string.nav_fork_conversation),
                    onClick = {
                        if (canForkWorktree) {
                            forkMenuExpanded = true
                        } else {
                            onFork?.invoke(effectiveForkSeq, false)
                        }
                    },
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.GitFork,
                        contentDescription = null,
                        tint = colors.fgMuted,
                        size = 14.dp,
                    )
                }
                if (canForkWorktree) {
                    OrbitCompactDropdownMenu(
                        expanded = forkMenuExpanded,
                        onDismissRequest = { forkMenuExpanded = false },
                        width = 240.dp,
                    ) {
                        OrbitMenuActionRow(
                            title = stringResource(R.string.nav_fork_conversation),
                            lucideIconRes = OrbitLucideIcons.GitFork,
                            onClick = {
                                forkMenuExpanded = false
                                onFork?.invoke(effectiveForkSeq, false)
                            },
                        )
                        OrbitMenuActionRow(
                            title = stringResource(R.string.nav_fork_conversation),
                            subtitle = stringResource(R.string.wave1_shell_sidebar_create_ws_worktree),
                            lucideIconRes = OrbitLucideIcons.GitBranch,
                            onClick = {
                                forkMenuExpanded = false
                                onFork?.invoke(effectiveForkSeq, true)
                            },
                        )
                    }
                }
            }
        }
        if (relTime.isNotEmpty()) {
            Text(
                text = relTime,
                style = typography.meta,
                color = colors.fgMuted,
                modifier = Modifier.padding(start = 2.dp),
            )
        }
    }
}

@Composable
private fun ThinkingHeaderLabel(
    stableKey: String,
    isActive: Boolean,
    startedAtMs: Long,
    thoughtDurationMs: Long,
    headline: String,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val inForeground = LocalOrbitAppInForeground.current
    var liveElapsedSec by remember(stableKey, isActive, startedAtMs) {
        val initial = if (isActive && startedAtMs > 0L) {
            ((System.currentTimeMillis() - startedAtMs) / 1000L).coerceAtLeast(0L)
        } else {
            0L
        }
        mutableLongStateOf(initial)
    }
    LaunchedEffect(stableKey, isActive, startedAtMs, inForeground) {
        if (!isActive || !inForeground) return@LaunchedEffect
        val baseStart = if (startedAtMs > 0L) startedAtMs else System.currentTimeMillis()
        while (true) {
            liveElapsedSec = ((System.currentTimeMillis() - baseStart) / 1000L).coerceAtLeast(0L)
            delay(1000L)
        }
    }
    val label = when {
        isActive -> {
            val base = stringResource(R.string.stage_w1_thinking_active)
            if (liveElapsedSec > 0L) "$base ${formatElapsedDurationSec(liveElapsedSec)}" else base
        }
        thoughtDurationMs >= 1000L -> stringResource(
            R.string.stage_w1_thought_for,
            formatElapsedDurationSec(thoughtDurationMs / 1000L),
        )
        headline.isNotBlank() -> headline
        else -> stringResource(R.string.stage_w1_thought_about_it)
    }
    Text(
        text = label,
        style = typography.subheadTabular,
        color = colors.fgSecondary,
        maxLines = 1,
        overflow = TextOverflow.Ellipsis,
        modifier = modifier,
    )
}

/**
 * Single-thought 1-tap direct expand row (`H-17`): skips any redundant outer wrapper and reveals
 * the thought text directly on tap, with a live elapsed timer isolated to [ThinkingHeaderLabel].
 */
@Composable
internal fun StageThinkingRow(
    row: StageDisplayRow.Thinking,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val reducedMotion = rememberReducedMotion()
    var expanded by rememberSaveable(row.stableKey) { mutableStateOf(false) }
    val hasBody = row.item.text.isNotBlank()

    Column(modifier = modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .then(
                    if (hasBody) {
                        Modifier
                            .minimumInteractiveComponentSize()
                            .clip(RoundedCornerShape(8.dp))
                            .semantics(mergeDescendants = true) {
                                stateDescription = disclosureStateText(expanded)
                            }
                            .clickable(role = Role.Button) {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                expanded = !expanded
                            }
                            .heightIn(min = 36.dp)
                            .padding(vertical = 6.dp, horizontal = 2.dp)
                    } else {
                        Modifier.padding(vertical = 6.dp, horizontal = 2.dp)
                    }
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        ) {
            if (row.isActive) {
                BreathingDot(color = colors.primary)
            } else {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Brain,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 14.dp,
                )
            }
            ThinkingHeaderLabel(
                stableKey = row.stableKey,
                isActive = row.isActive,
                startedAtMs = row.startedAtMs,
                thoughtDurationMs = row.thoughtDurationMs,
                headline = row.item.headline,
                modifier = Modifier.weight(1f, fill = false),
            )
            if (hasBody) {
                OrbitDisclosureChevron(
                    expanded = expanded,
                    tint = colors.fgMuted,
                    size = 14.dp,
                    label = "single_think_chevron",
                )
            }
        }

        if (hasBody) {
            AnimatedVisibility(
                visible = expanded,
                enter = expandVertically(
                    animationSpec = OrbitMotion.uiSpec(reducedMotion),
                    expandFrom = Alignment.Top,
                ) + fadeIn(OrbitMotion.uiSpec(reducedMotion)),
                exit = shrinkVertically(
                    animationSpec = OrbitMotion.exitSpec(reducedMotion),
                    shrinkTowards = Alignment.Top,
                ) + fadeOut(OrbitMotion.exitSpec(reducedMotion)),
            ) {
                SelectionContainer(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(top = OrbitSpacing.xs)
                        .orbitHairlineStepRail(colors.hairline),
                ) {
                    Text(
                        text = row.item.text.trim(),
                        style = typography.meta,
                        color = colors.fgSecondary,
                    )
                }
            }
        }
    }
}

@Composable
private fun StepGroupHeaderLabel(
    stableKey: String,
    isActive: Boolean,
    startedAtMs: Long,
    thoughtOnly: Boolean,
    disclosureMode: StepDisclosureMode,
    workSummaryLabel: String,
    workSummaryLiveLabel: String,
    workDurationMs: Long,
    thoughtDurationMs: Long,
    stepCount: Int,
    unrecoveredFailureCount: Int,
    workSummaryIncludesFailure: Boolean,
    hasUnrecoveredFailure: Boolean,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val inForeground = LocalOrbitAppInForeground.current
    var liveElapsedSec by remember(stableKey, isActive, startedAtMs) {
        val initial = if (isActive && startedAtMs > 0L) {
            ((System.currentTimeMillis() - startedAtMs) / 1000L).coerceAtLeast(0L)
        } else {
            0L
        }
        mutableLongStateOf(initial)
    }
    LaunchedEffect(stableKey, isActive, startedAtMs, inForeground) {
        if (!isActive || !inForeground) return@LaunchedEffect
        val baseStart = if (startedAtMs > 0L) startedAtMs else System.currentTimeMillis()
        while (true) {
            liveElapsedSec = ((System.currentTimeMillis() - baseStart) / 1000L).coerceAtLeast(0L)
            delay(1000L)
        }
    }
    val baseLabel = when {
        isActive -> {
            val raw = if (thoughtOnly) {
                stringResource(R.string.stage_w1_thinking_active)
            } else {
                workSummaryLiveLabel.ifBlank { stringResource(R.string.stage_w1_working) }
            }
            if (liveElapsedSec > 0L) "$raw · ${formatElapsedDurationSec(liveElapsedSec)}" else raw
        }
        thoughtOnly -> {
            if (thoughtDurationMs >= 1000L) {
                stringResource(
                    R.string.stage_w1_thought_for,
                    formatElapsedDurationSec(thoughtDurationMs / 1000L),
                )
            } else {
                stringResource(R.string.stage_w1_thought_process)
            }
        }
        disclosureMode == StepDisclosureMode.WORKED -> {
            if (workDurationMs >= 1000L) {
                stringResource(
                    R.string.stage_w1_worked_for,
                    formatElapsedDurationSec(workDurationMs / 1000L),
                )
            } else {
                stringResource(R.string.stage_w1_worked)
            }
        }
        else -> {
            workSummaryLabel.ifBlank {
                if (workDurationMs >= 1000L) {
                    stringResource(
                        R.string.stage_w1_worked_for,
                        formatElapsedDurationSec(workDurationMs / 1000L),
                    )
                } else {
                    "$stepCount steps"
                }
            }
        }
    }
    val failedSuffix = if (hasUnrecoveredFailure && !workSummaryIncludesFailure) {
        " · ${stringResource(R.string.stage_w1_failed_count_suffix, unrecoveredFailureCount)}"
    } else {
        ""
    }
    Text(
        text = "$baseLabel$failedSuffix",
        style = typography.subheadTabular,
        color = if (hasUnrecoveredFailure) colors.dangerRemoved else colors.fgSecondary,
        maxLines = 1,
        overflow = TextOverflow.Ellipsis,
        modifier = modifier,
    )
}

private class StepGroupAutoCollapseTracker(
    var prevCandidate: Boolean,
    var prevMode: FfiStepDisplayMode,
)

/**
 * Collapsible step-group disclosure row (`H-17`):
 * - `Worked for X` / `Thought for X` / natural summary
 * - Appends `%d failed` ONLY for `countTrailingUnrecoveredFailures` (`row.unrecoveredFailureCount`)
 * - Outer-only expansion governed by `stepDisplayMode` (`ALWAYS_COLLAPSED` / `EXPAND_ACTIVE` /
 *   `ALWAYS_EXPANDED`) with a zero-flicker 300ms auto-collapse debounce keyed strictly by `row.stableKey`
 * - Never auto-expands `earlierStepsRevealed` (`> 12` steps -> show recent 8) or inner thinking/tool rows
 */
@Composable
internal fun StageStepGroupRow(
    row: StageDisplayRow.StepGroup,
    activeCwd: String,
    describeStep: suspend (FfiTimelineItem) -> FfiToolStepDescriptor?,
    onOpenDiffFile: (String) -> Unit,
    onQuoteDiffLine: (path: String, lineLabel: String, content: String) -> Unit,
    onOpenFilePath: ((String) -> Unit)? = null,
    stepDisplayMode: FfiStepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
    onInterruptDeliver: (() -> Unit)? = null,
    currentHostId: String? = null,
    currentAgentId: String? = null,
    onOpenSourceAgent: ((hostId: String, agentId: String) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val haptics = rememberOrbitHaptics()
    val reducedMotion = rememberReducedMotion()

    // 0 = untouched, 1 = user expanded, -1 = user collapsed; keyed by globally stable row key.
    var userExpandState by rememberSaveable(row.stableKey) { mutableIntStateOf(0) }
    var earlierStepsRevealed by rememberSaveable("${row.stableKey}:earlier") { mutableStateOf(false) }

    val isAutoExpandCandidate = isStepGroupAutoExpandCandidate(
        stepDisplayMode = stepDisplayMode,
        isActive = row.isActive,
        isTrailingLatest = row.isTrailingLatest,
    )
    // Remembered strictly by `row.stableKey` for LazyColumn recycling safety.
    // On initial mount of a historical/settled group, `prevCandidate` is false -> 0ms, zero flash.
    val collapseTracker = remember(row.stableKey) {
        StepGroupAutoCollapseTracker(
            prevCandidate = isAutoExpandCandidate,
            prevMode = stepDisplayMode,
        )
    }
    var holdingState by remember(row.stableKey) { mutableStateOf(false) }
    val holdingAutoCollapse = computeStepGroupAutoCollapseHold(
        prevCandidate = collapseTracker.prevCandidate,
        prevMode = collapseTracker.prevMode,
        wasHolding = holdingState,
        isAutoExpandCandidate = isAutoExpandCandidate,
        stepDisplayMode = stepDisplayMode,
        userExpandState = userExpandState,
        autoOpenForError = row.autoOpenForError,
    )
    SideEffect {
        collapseTracker.prevCandidate = isAutoExpandCandidate
        collapseTracker.prevMode = stepDisplayMode
        if (holdingState != holdingAutoCollapse) {
            holdingState = holdingAutoCollapse
        }
    }
    LaunchedEffect(row.stableKey, holdingAutoCollapse) {
        if (holdingAutoCollapse) {
            delay(STEP_GROUP_AUTO_COLLAPSE_DELAY_MS)
            holdingState = false
        }
    }

    val effectiveExpanded = resolveStepGroupEffectiveExpanded(
        userExpandState = userExpandState,
        autoOpenForError = row.autoOpenForError,
        stepDisplayMode = stepDisplayMode,
        isAutoExpandCandidate = isAutoExpandCandidate,
        holdingAutoCollapse = holdingAutoCollapse,
    )

    val thoughtOnly = remember(row.items) { isThoughtOnlyStepGroup(row.items) }
    val hasUnrecoveredFailure = row.unrecoveredFailureCount > 0

    val foldSlice = remember(row.items, row.foldHint, earlierStepsRevealed) {
        resolveStepFoldSlice(
            items = row.items,
            foldHint = row.foldHint,
            earlierStepsRevealed = earlierStepsRevealed,
        )
    }

    Column(modifier = modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .minimumInteractiveComponentSize()
                .clip(RoundedCornerShape(8.dp))
                .semantics(mergeDescendants = true) {
                    stateDescription = disclosureStateText(effectiveExpanded)
                }
                .clickable(role = Role.Button) {
                    haptics.perform(OrbitHapticTier.SELECTION)
                    userExpandState = if (effectiveExpanded) -1 else 1
                }
                .heightIn(min = 36.dp)
                .padding(vertical = 6.dp, horizontal = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        ) {
            if (row.isActive) {
                BreathingDot(color = colors.primary)
            } else {
                OrbitDisclosureChevron(
                    expanded = effectiveExpanded,
                    tint = if (hasUnrecoveredFailure) colors.dangerRemoved else colors.fgMuted,
                    size = 14.dp,
                    label = "step_group_chevron",
                )
            }
            StepGroupHeaderLabel(
                stableKey = row.stableKey,
                isActive = row.isActive,
                startedAtMs = row.startedAtMs,
                thoughtOnly = thoughtOnly,
                disclosureMode = row.disclosureMode,
                workSummaryLabel = row.workSummaryLabel,
                workSummaryLiveLabel = row.workSummaryLiveLabel,
                workDurationMs = row.workDurationMs,
                thoughtDurationMs = row.thoughtDurationMs,
                stepCount = row.items.size,
                unrecoveredFailureCount = row.unrecoveredFailureCount,
                workSummaryIncludesFailure = row.workSummaryIncludesFailure,
                hasUnrecoveredFailure = hasUnrecoveredFailure,
                modifier = Modifier.weight(1f, fill = false),
            )
            if (row.isActive) {
                OrbitDisclosureChevron(
                    expanded = effectiveExpanded,
                    tint = colors.fgMuted,
                    size = 13.dp,
                    label = "step_group_active_chevron",
                )
            }
        }

        AnimatedVisibility(
            visible = effectiveExpanded,
            enter = expandVertically(
                animationSpec = OrbitMotion.uiSpec(reducedMotion),
                expandFrom = Alignment.Top,
            ) + fadeIn(OrbitMotion.uiSpec(reducedMotion)),
            exit = shrinkVertically(
                animationSpec = OrbitMotion.exitSpec(reducedMotion),
                shrinkTowards = Alignment.Top,
            ) + fadeOut(OrbitMotion.exitSpec(reducedMotion)),
        ) {
            val visibleItems = remember(row.items, foldSlice.startIndex) {
                if (foldSlice.startIndex > 0 && foldSlice.startIndex < row.items.size) {
                    row.items.subList(foldSlice.startIndex, row.items.size)
                } else {
                    row.items
                }
            }
            HairlineStepRail(
                steps = visibleItems,
                startIndexOffset = foldSlice.startIndex,
                hiddenEarlierCount = foldSlice.hiddenCount,
                trailingFailureStart = foldSlice.trailingFailureStart,
                onRevealEarlier = { earlierStepsRevealed = true },
                isTurnActive = row.isActive,
                activeCwd = activeCwd,
                describeStep = describeStep,
                onOpenDiffFile = onOpenDiffFile,
                onQuoteDiffLine = onQuoteDiffLine,
                onOpenFilePath = onOpenFilePath,
                onInterruptDeliver = onInterruptDeliver,
                currentHostId = currentHostId,
                currentAgentId = currentAgentId,
                onOpenSourceAgent = onOpenSourceAgent,
                modifier = Modifier.padding(top = OrbitSpacing.xs),
            )
        }
    }
}

@Composable
private fun HairlineStepRail(
    steps: List<FfiTimelineItem>,
    startIndexOffset: Int,
    hiddenEarlierCount: Int,
    trailingFailureStart: Int?,
    onRevealEarlier: () -> Unit,
    isTurnActive: Boolean,
    activeCwd: String,
    describeStep: suspend (FfiTimelineItem) -> FfiToolStepDescriptor?,
    onOpenDiffFile: (String) -> Unit,
    onQuoteDiffLine: (path: String, lineLabel: String, content: String) -> Unit,
    onOpenFilePath: ((String) -> Unit)? = null,
    onInterruptDeliver: (() -> Unit)? = null,
    currentHostId: String? = null,
    currentAgentId: String? = null,
    onOpenSourceAgent: ((hostId: String, agentId: String) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()

    Column(
        modifier = modifier
            .fillMaxWidth()
            .orbitHairlineStepRail(colors.hairline),
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        if (hiddenEarlierCount > 0) {
            val revealShape = RoundedCornerShape(7.dp)
            Row(
                modifier = Modifier
                    .minimumInteractiveComponentSize()
                    .clip(revealShape)
                    .background(colors.subtleFill, revealShape)
                    .border(OrbitSpacing.hairline, colors.hairline, revealShape)
                    .clickable(role = Role.Button) {
                        haptics.perform(OrbitHapticTier.SELECTION)
                        onRevealEarlier()
                    }
                    .heightIn(min = 36.dp)
                    .padding(horizontal = 10.dp, vertical = 6.dp),
                horizontalArrangement = Arrangement.spacedBy(5.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.ChevronsUpDown,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 12.dp,
                )
                Text(
                    text = if (hiddenEarlierCount == 1) {
                        stringResource(R.string.stage_w1_show_earlier_step)
                    } else {
                        stringResource(R.string.stage_w1_show_earlier_steps, hiddenEarlierCount)
                    },
                    style = typography.metaMedium,
                    color = colors.fgSecondary,
                )
            }
        }

        steps.forEachIndexed { localIdx, step ->
            val originalIndex = startIndexOffset + localIdx
            val stableKey = stableTimelineItemKey(step)
            val autoExpand = !isTurnActive && shouldAutoExpandToolStep(originalIndex, step, trailingFailureStart)
            key(stableKey) {
                StepRow(
                    item = step,
                    stableKey = stableKey,
                    autoExpandForError = autoExpand,
                    isTurnActive = isTurnActive,
                    activeCwd = activeCwd,
                    describeStep = describeStep,
                    onOpenDiffFile = onOpenDiffFile,
                    onQuoteDiffLine = onQuoteDiffLine,
                    onOpenFilePath = onOpenFilePath,
                    onInterruptDeliver = onInterruptDeliver,
                    currentHostId = currentHostId,
                    currentAgentId = currentAgentId,
                    onOpenSourceAgent = onOpenSourceAgent,
                )
            }
        }
    }
}

@Composable
private fun StepRow(
    item: FfiTimelineItem,
    stableKey: String,
    autoExpandForError: Boolean,
    isTurnActive: Boolean,
    activeCwd: String,
    describeStep: suspend (FfiTimelineItem) -> FfiToolStepDescriptor?,
    onOpenDiffFile: (String) -> Unit,
    onQuoteDiffLine: (path: String, lineLabel: String, content: String) -> Unit,
    onOpenFilePath: ((String) -> Unit)? = null,
    onInterruptDeliver: (() -> Unit)? = null,
    currentHostId: String? = null,
    currentAgentId: String? = null,
    onOpenSourceAgent: ((hostId: String, agentId: String) -> Unit)? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val reducedMotion = rememberReducedMotion()

    when (item) {
        is FfiTimelineItem.AssistantThinking -> {
            var expanded by rememberSaveable(stableKey) { mutableStateOf(false) }
            val hasBody = item.text.isNotBlank()
            Column(modifier = Modifier.fillMaxWidth()) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .then(
                            if (hasBody) {
                                Modifier
                                    .minimumInteractiveComponentSize()
                                    .clip(RoundedCornerShape(6.dp))
                                    .semantics(mergeDescendants = true) {
                                        stateDescription = disclosureStateText(expanded)
                                    }
                                    .clickable(role = Role.Button) {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        expanded = !expanded
                                    }
                                    .heightIn(min = 36.dp)
                                    .padding(vertical = 6.dp)
                            } else {
                                Modifier.padding(vertical = 4.dp)
                            }
                        ),
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Brain,
                        contentDescription = null,
                        tint = colors.fgMuted,
                        size = 13.dp,
                    )
                    Text(
                        text = item.headline.ifBlank { stringResource(R.string.stage_w1_thought_about_it) },
                        style = typography.metaMedium,
                        color = colors.fgSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    if (hasBody) {
                        OrbitDisclosureChevron(
                            expanded = expanded,
                            tint = colors.fgMuted,
                            size = 13.dp,
                            label = "think_chevron",
                        )
                    }
                }

                if (hasBody) {
                    AnimatedVisibility(
                        visible = expanded,
                        enter = expandVertically(
                            animationSpec = OrbitMotion.uiSpec(reducedMotion),
                            expandFrom = Alignment.Top,
                        ) + fadeIn(OrbitMotion.uiSpec(reducedMotion)),
                        exit = shrinkVertically(
                            animationSpec = OrbitMotion.exitSpec(reducedMotion),
                            shrinkTowards = Alignment.Top,
                        ) + fadeOut(OrbitMotion.exitSpec(reducedMotion)),
                    ) {
                        SelectionContainer {
                            Text(
                                text = item.text.trim(),
                                style = typography.meta,
                                color = colors.fgSecondary,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(start = OrbitSpacing.lg, top = 2.dp, bottom = OrbitSpacing.xs),
                            )
                        }
                    }
                }
            }
        }

        is FfiTimelineItem.ToolCall -> {
            StageToolStepRow(
                item = item,
                stableKey = stableKey,
                activeCwd = activeCwd,
                autoExpandForError = autoExpandForError,
                isTurnActive = isTurnActive,
                describeStep = describeStep,
                onOpenDiffFile = onOpenDiffFile,
                onQuoteDiffLine = onQuoteDiffLine,
                onOpenFilePath = onOpenFilePath,
            )
        }

        is FfiTimelineItem.Notice -> StageNoticeBannerRow(notice = item)
        is FfiTimelineItem.AssistantMessage -> {
            MarkdownBlocks(
                blocks = item.blocks,
                fallbackText = item.text,
            )
        }
        is FfiTimelineItem.AgentMessage -> {
            AgentMessageBody(
                message = item,
                onInterruptDeliver = onInterruptDeliver,
                onOpenSourceAgent = onOpenSourceAgent,
                currentHostId = currentHostId,
                currentAgentId = currentAgentId,
            )
        }
        is FfiTimelineItem.PermissionRequest,
        is FfiTimelineItem.QuestionRequest,
        is FfiTimelineItem.UserPrompt -> Unit
    }
}

@Composable
internal fun StageToolStepRow(
    item: FfiTimelineItem.ToolCall,
    stableKey: String,
    activeCwd: String,
    autoExpandForError: Boolean,
    describeStep: suspend (FfiTimelineItem) -> FfiToolStepDescriptor?,
    onOpenDiffFile: (String) -> Unit,
    onQuoteDiffLine: (path: String, lineLabel: String, content: String) -> Unit,
    onOpenFilePath: ((String) -> Unit)? = null,
    modifier: Modifier = Modifier,
    isTurnActive: Boolean = true,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val reducedMotion = rememberReducedMotion()
    val latestItem by rememberUpdatedState(item)
    val latestDescribeStep by rememberUpdatedState(describeStep)

    // Key by stable tool call identity/status so streaming previewBody chunks neither flicker
    // the verb back to "Run" nor spam redundant UniFFI describeStep calls.
    val descriptorIdentity = item.callId.ifBlank { stableKey }
    var resolvedDescriptor by remember(descriptorIdentity, activeCwd) {
        mutableStateOf(item.stepDescriptor)
    }
    LaunchedEffect(descriptorIdentity, item.seq, item.status, item.stepDescriptor, activeCwd) {
        val inline = item.stepDescriptor
        if (inline != null) {
            resolvedDescriptor = inline
        } else {
            val fetched = latestDescribeStep(latestItem)
            if (fetched != null) {
                resolvedDescriptor = fetched
            }
        }
    }
    val descriptor = item.stepDescriptor ?: resolvedDescriptor
    val stepKind = descriptor?.kind
    val verb = descriptor?.verb?.takeIf { it.isNotBlank() } ?: "Run"
    val targetRaw = descriptor?.target?.takeIf { it.isNotBlank() } ?: item.summaryTitle
    val targetDisplay = remember(targetRaw, activeCwd) {
        OrbitFormatters.stripWorkspacePrefix(targetRaw, activeCwd)
    }
    val failed = item.status == FfiToolStatus.FAILED || item.status == FfiToolStatus.DENIED
    val running = isTurnActive && item.status == FfiToolStatus.RUNNING

    var userToggle by rememberSaveable(stableKey) { mutableIntStateOf(0) }
    val expanded = when {
        userToggle > 0 -> true
        userToggle < 0 -> false
        else -> autoExpandForError
    }
    val hasDetails = item.diffFiles.isNotEmpty() ||
        !item.previewBody.isNullOrBlank() ||
        item.detail !is FfiToolCallDetail.FileRead
    val directImageReadPath = remember(failed, descriptor?.kind, descriptor?.openPath, item.detail) {
        if (failed) {
            null
        } else {
            val candidate = when (val d = item.detail) {
                is FfiToolCallDetail.FileRead -> descriptor?.openPath?.takeIf { it.isNotBlank() } ?: d.path
                else -> if (descriptor?.kind == FfiToolStepKind.FILE_READ) descriptor.openPath else null
            }
            candidate?.takeIf { it.isNotBlank() && isDirectImagePreviewPath(it) }
        }
    }
    val canDirectOpenImage = directImageReadPath != null && onOpenFilePath != null

    Column(modifier = modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .then(
                    if (canDirectOpenImage) {
                        Modifier
                            .minimumInteractiveComponentSize()
                            .clip(RoundedCornerShape(6.dp))
                            .clickable(role = Role.Button) {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onOpenFilePath?.invoke(directImageReadPath!!)
                            }
                            .heightIn(min = 36.dp)
                            .padding(vertical = 6.dp)
                    } else if (hasDetails) {
                        Modifier
                            .minimumInteractiveComponentSize()
                            .clip(RoundedCornerShape(6.dp))
                            .semantics(mergeDescendants = true) {
                                stateDescription = disclosureStateText(expanded)
                            }
                            .clickable(role = Role.Button) {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                userToggle = if (expanded) -1 else 1
                            }
                            .heightIn(min = 36.dp)
                            .padding(vertical = 6.dp)
                    } else {
                        Modifier.padding(vertical = 4.dp)
                    }
                ),
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (running) {
                BreathingDot(color = colors.fgSecondary)
            } else {
                OrbitLucideIcon(
                    iconRes = semanticLucideStepIcon(stepKind, targetDisplay),
                    contentDescription = null,
                    tint = if (failed) colors.dangerRemoved else colors.fgMuted,
                    size = 13.dp,
                )
            }

            Text(
                text = verb,
                style = typography.metaMedium,
                color = if (failed) colors.dangerRemoved else colors.fgSecondary,
                maxLines = 1,
            )

            Text(
                text = targetDisplay,
                style = typography.code,
                color = if (failed) colors.dangerRemoved else colors.fgPrimary,
                maxLines = 1,
                overflow = TextOverflow.MiddleEllipsis,
                modifier = Modifier.weight(1f),
            )

            if (descriptor != null && (descriptor.additions > 0u || descriptor.deletions > 0u)) {
                if (descriptor.additions > 0u) {
                    Text(
                        text = "+${descriptor.additions}",
                        style = typography.meta,
                        color = colors.directAdded,
                    )
                }
                if (descriptor.deletions > 0u) {
                    Text(
                        text = "-${descriptor.deletions}",
                        style = typography.meta,
                        color = colors.dangerRemoved,
                    )
                }
            }

            descriptor?.secondaryMeta?.takeIf { it.isNotBlank() }?.let { meta ->
                Text(
                    text = meta,
                    style = typography.meta,
                    color = colors.fgMuted,
                    maxLines = 1,
                )
            }

            if (hasDetails && !canDirectOpenImage) {
                OrbitDisclosureChevron(
                    expanded = expanded,
                    tint = colors.fgMuted,
                    size = 13.dp,
                    label = "tool_chevron",
                )
            }
        }

        if (hasDetails && !canDirectOpenImage) {
            AnimatedVisibility(
                visible = expanded,
                enter = expandVertically(
                    animationSpec = OrbitMotion.uiSpec(reducedMotion),
                    expandFrom = Alignment.Top,
                ) + fadeIn(OrbitMotion.uiSpec(reducedMotion)),
                exit = shrinkVertically(
                    animationSpec = OrbitMotion.exitSpec(reducedMotion),
                    shrinkTowards = Alignment.Top,
                ) + fadeOut(OrbitMotion.exitSpec(reducedMotion)),
            ) {
                ToolStepDetailPanel(
                    item = item,
                    descriptor = descriptor,
                    onOpenDiffFile = onOpenDiffFile,
                    onQuoteDiffLine = onQuoteDiffLine,
                    modifier = Modifier.padding(top = OrbitSpacing.xs, bottom = OrbitSpacing.xs),
                )
            }
        }
    }
}

private fun buildToolSnippetAndCopyPayload(
    item: FfiTimelineItem.ToolCall,
    descriptor: FfiToolStepDescriptor?,
): Pair<String, String> = when (val d = item.detail) {
    is FfiToolCallDetail.Shell -> {
        val header = buildString {
            append("$ ${d.command}")
            d.exitCode?.let { append("  (exit $it)") }
        }
        val body = d.outputPreview?.trim().orEmpty().ifEmpty { item.previewBody?.trim().orEmpty() }
        val combined = if (body.isNotEmpty()) "$header\n$body" else header
        combined to combined
    }
    is FfiToolCallDetail.FileRead -> {
        val loc = buildString {
            append(d.path)
            if (d.startLine != null && d.endLine != null) {
                append(":${d.startLine}-${d.endLine}")
            }
        }
        val body = item.previewBody?.trim().orEmpty()
        val display = if (body.isNotEmpty()) "$loc\n$body" else loc
        display to (body.ifEmpty { loc })
    }
    is FfiToolCallDetail.FileEdit -> {
        val patch = d.unifiedDiff?.trim().orEmpty().ifEmpty { item.previewBody?.trim().orEmpty() }
        patch to (patch.ifEmpty { d.path })
    }
    is FfiToolCallDetail.Search -> {
        val q = if (d.scope != null) "${d.query} (${d.scope})" else d.query
        val body = item.previewBody?.trim().orEmpty()
        val combined = if (body.isNotEmpty()) "$q\n$body" else q
        combined to combined
    }
    is FfiToolCallDetail.Subagent -> {
        val body = buildString {
            if (d.role.isNotBlank()) appendLine(d.role)
            if (d.promptPreview.isNotBlank()) appendLine(d.promptPreview)
            item.previewBody?.trim()?.takeIf { it.isNotEmpty() }?.let { append(it) }
        }.trim()
        body to body
    }
    is FfiToolCallDetail.Generic -> {
        val preview = item.previewBody?.trim().orEmpty().ifEmpty { d.argumentsJson.trim() }
        preview to preview
    }
}

@Composable
private fun ToolStepDetailPanel(
    item: FfiTimelineItem.ToolCall,
    descriptor: FfiToolStepDescriptor?,
    onOpenDiffFile: (String) -> Unit,
    onQuoteDiffLine: (path: String, lineLabel: String, content: String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val panelShape = RoundedCornerShape(10.dp)
    val (snippetText, copyPayload) = remember(item, descriptor) {
        buildToolSnippetAndCopyPayload(item, descriptor)
    }
    var copied by remember(item.callId) { mutableStateOf(false) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500L)
            copied = false
        }
    }

    Column(
        modifier = modifier
            .fillMaxWidth()
            .clip(panelShape)
            .background(colors.code, panelShape)
            .border(OrbitSpacing.hairline, colors.hairline, panelShape)
            .padding(OrbitSpacing.sm),
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        if (snippetText.isNotEmpty()) {
            val snippetScrollState = rememberScrollState()
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.Top,
            ) {
                SelectionContainer(
                    modifier = Modifier
                        .weight(1f)
                        .orbitHorizontalScrollDrawerArbitration(snippetScrollState)
                        .horizontalScroll(snippetScrollState),
                ) {
                    Text(
                        text = snippetText,
                        style = typography.code,
                        color = colors.fgPrimary,
                    )
                }
                if (copyPayload.isNotEmpty()) {
                    OrbitCompactIconAction(
                        contentDescription = stringResource(
                            if (copied) R.string.nav_copied else R.string.nav_copy
                        ),
                        onClick = {
                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                            cm?.setPrimaryClip(ClipData.newPlainText("step_output", copyPayload))
                            copied = true
                        },
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                            contentDescription = null,
                            tint = if (copied) colors.directAdded else colors.fgMuted,
                            size = 13.dp,
                        )
                    }
                }
            }
        }

        item.diffFiles.forEach { diffFile ->
            InlineDiffFileBlock(
                diffFile = diffFile,
                onOpenDiffFile = { onOpenDiffFile(diffFile.path) },
                onQuoteDiffLine = onQuoteDiffLine,
            )
        }
    }
}

@Composable
private fun InlineDiffFileBlock(
    diffFile: FfiDiffFile,
    onOpenDiffFile: () -> Unit,
    onQuoteDiffLine: (path: String, lineLabel: String, content: String) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val quoteClickLabel = stringResource(R.string.files_quote_composer)
    val shape = RoundedCornerShape(8.dp)

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.canvas, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .minimumInteractiveComponentSize()
                .clickable(role = Role.Button) {
                    haptics.perform(OrbitHapticTier.ACTION)
                    onOpenDiffFile()
                }
                .heightIn(min = 40.dp)
                .padding(horizontal = OrbitSpacing.sm, vertical = 8.dp),
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            OrbitLucideIcon(
                iconRes = semanticLucideFileIcon(OrbitFormatters.shortPath(diffFile.path)),
                contentDescription = null,
                tint = colors.fgSecondary,
                size = 13.dp,
            )
            Text(
                text = OrbitFormatters.shortPath(diffFile.path),
                style = typography.codeMedium,
                color = colors.fgPrimary,
                maxLines = 1,
                overflow = TextOverflow.MiddleEllipsis,
                modifier = Modifier.weight(1f),
            )
            if (diffFile.additions > 0u) {
                Text(
                    text = "+${diffFile.additions}",
                    style = typography.meta,
                    color = colors.directAdded,
                )
            }
            if (diffFile.deletions > 0u) {
                Text(
                    text = "-${diffFile.deletions}",
                    style = typography.meta,
                    color = colors.dangerRemoved,
                )
            }
        }

        if (diffFile.lines.isNotEmpty()) {
            val diffScrollState = rememberScrollState()
            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
            SelectionContainer {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .orbitHorizontalScrollDrawerArbitration(diffScrollState)
                        .horizontalScroll(diffScrollState)
                        .padding(vertical = 4.dp),
                ) {
                    diffFile.lines.take(30).forEach { line ->
                        val bg = when (line.kind) {
                            FfiDiffLineKind.ADDED -> colors.diffAddedBg
                            FfiDiffLineKind.REMOVED -> colors.diffRemovedBg
                            else -> Color.Transparent
                        }
                        val fg = when (line.kind) {
                            FfiDiffLineKind.ADDED -> colors.directAdded
                            FfiDiffLineKind.REMOVED -> colors.dangerRemoved
                            FfiDiffLineKind.HUNK_HEADER,
                            FfiDiffLineKind.META -> colors.fgMuted
                            FfiDiffLineKind.CONTEXT -> colors.fgSecondary
                        }
                        val prefix = when (line.kind) {
                            FfiDiffLineKind.ADDED -> "+"
                            FfiDiffLineKind.REMOVED -> "-"
                            else -> " "
                        }
                        val lineNo = (line.newLine ?: line.oldLine)?.toString() ?: ""
                        val quotable = line.kind == FfiDiffLineKind.ADDED || line.kind == FfiDiffLineKind.REMOVED
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .background(bg)
                                .then(
                                    if (quotable) {
                                        Modifier.clickable(
                                            role = Role.Button,
                                            onClickLabel = quoteClickLabel,
                                        ) {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            onQuoteDiffLine(diffFile.path, lineNo, line.content)
                                        }
                                    } else {
                                        Modifier
                                    }
                                )
                                .padding(horizontal = OrbitSpacing.sm, vertical = 2.dp),
                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                        ) {
                            Text(
                                text = lineNo.padStart(4),
                                style = typography.code,
                                color = colors.fgMuted,
                            )
                            Text(
                                text = "$prefix${line.content}",
                                style = typography.code,
                                color = fg,
                            )
                        }
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun StageChangesBarRow(
    diffs: List<FfiTurnFileDiffSummary>,
    activeCwd: String,
    onOpenDiffFile: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val reducedMotion = rememberReducedMotion()
    var expanded by remember { mutableStateOf(false) }

    val totalAdditions = remember(diffs) { diffs.sumOf { it.additions.toLong() } }
    val totalDeletions = remember(diffs) { diffs.sumOf { it.deletions.toLong() } }
    val isMultiFile = diffs.size > 1
    val shape = RoundedCornerShape(10.dp)

    Column(
        modifier = modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.subtleFill, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .minimumInteractiveComponentSize()
                .semantics(mergeDescendants = true) {
                    if (isMultiFile) {
                        stateDescription = disclosureStateText(expanded)
                    }
                }
                .clickable(role = Role.Button) {
                    haptics.perform(if (isMultiFile) OrbitHapticTier.SELECTION else OrbitHapticTier.ACTION)
                    if (diffs.size == 1) {
                        onOpenDiffFile(diffs.first().path)
                    } else {
                        expanded = !expanded
                    }
                }
                .heightIn(min = 44.dp)
                .padding(horizontal = OrbitSpacing.sm, vertical = 10.dp),
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.FileDiff,
                contentDescription = null,
                tint = colors.fgSecondary,
                size = 14.dp,
            )
            Text(
                text = if (diffs.size == 1) {
                    OrbitFormatters.stripWorkspacePrefix(diffs.first().path, activeCwd)
                } else {
                    stringResource(R.string.stage_w1_files_changed, diffs.size)
                },
                style = typography.metaMedium,
                color = colors.fgPrimary,
                maxLines = 1,
                overflow = if (diffs.size == 1) TextOverflow.MiddleEllipsis else TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            if (totalAdditions > 0L) {
                Text(
                    text = "+$totalAdditions",
                    style = typography.meta,
                    color = colors.directAdded,
                )
            }
            if (totalDeletions > 0L) {
                Text(
                    text = "-$totalDeletions",
                    style = typography.meta,
                    color = colors.dangerRemoved,
                )
            }
            if (isMultiFile) {
                OrbitDisclosureChevron(
                    expanded = expanded,
                    tint = colors.fgMuted,
                    size = 14.dp,
                    label = "changes_chevron",
                )
            }
        }

        if (isMultiFile) {
            AnimatedVisibility(
                visible = expanded,
                enter = expandVertically(
                    animationSpec = OrbitMotion.uiSpec(reducedMotion),
                    expandFrom = Alignment.Top,
                ) + fadeIn(OrbitMotion.uiSpec(reducedMotion)),
                exit = shrinkVertically(
                    animationSpec = OrbitMotion.exitSpec(reducedMotion),
                    shrinkTowards = Alignment.Top,
                ) + fadeOut(OrbitMotion.exitSpec(reducedMotion)),
            ) {
                FlowRow(
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    modifier = Modifier.padding(
                        start = OrbitSpacing.sm,
                        end = OrbitSpacing.sm,
                        bottom = OrbitSpacing.sm,
                    ),
                ) {
                    diffs.forEach { d ->
                        val pillShape = RoundedCornerShape(7.dp)
                        Row(
                            modifier = Modifier
                                .minimumInteractiveComponentSize()
                                .clip(pillShape)
                                .background(colors.canvas, pillShape)
                                .border(OrbitSpacing.hairline, colors.hairline, pillShape)
                                .clickable(role = Role.Button) {
                                    haptics.perform(OrbitHapticTier.ACTION)
                                    onOpenDiffFile(d.path)
                                }
                                .heightIn(min = 36.dp)
                                .padding(horizontal = 8.dp, vertical = 6.dp),
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(
                                text = OrbitFormatters.shortPath(d.path),
                                style = typography.code,
                                color = colors.fgPrimary,
                                maxLines = 1,
                                overflow = TextOverflow.MiddleEllipsis,
                                modifier = Modifier.widthIn(max = 220.dp),
                            )
                            if (d.additions > 0u) {
                                Text(
                                    text = "+${d.additions}",
                                    style = typography.meta,
                                    color = colors.directAdded,
                                )
                            }
                            if (d.deletions > 0u) {
                                Text(
                                    text = "-${d.deletions}",
                                    style = typography.meta,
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

@Composable
internal fun StageNoticeBannerRow(
    notice: FfiTimelineItem.Notice,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val isErr = notice.level.equals("error", ignoreCase = true)
    val shape = RoundedCornerShape(10.dp)
    val retry = notice.retry

    if (retry != null && retry.recovered) {
        val haptics = rememberOrbitHaptics()
        var expanded by remember(notice.seq) { mutableStateOf(false) }
        val detail = retry.detail.trim()
        val label = if (retry.attempt <= 1u) {
            stringResource(R.string.stage_retry_recovered_one)
        } else {
            stringResource(R.string.stage_retry_recovered_many, retry.attempt.toInt())
        }
        Column(
            modifier = modifier
                .fillMaxWidth()
                .clip(shape)
                .background(colors.subtleFill, shape)
                .border(OrbitSpacing.hairline, colors.hairline, shape),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .then(
                        if (detail.isNotEmpty()) {
                            Modifier
                                .minimumInteractiveComponentSize()
                                .semantics(mergeDescendants = true) {
                                    stateDescription = disclosureStateText(expanded)
                                }
                                .clickable(role = Role.Button) {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    expanded = !expanded
                                }
                                .heightIn(min = OrbitSpacing.touchTarget)
                                .padding(horizontal = OrbitSpacing.md, vertical = 10.dp)
                        } else {
                            Modifier.padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm)
                        }
                    ),
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                verticalAlignment = if (detail.isNotEmpty()) Alignment.CenterVertically else Alignment.Top,
            ) {
                val firstLineHeight = with(LocalDensity.current) { typography.meta.lineHeight.toDp() }
                Box(
                    modifier = Modifier.heightIn(min = firstLineHeight),
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.RotateCw,
                        contentDescription = null,
                        tint = colors.warning,
                        size = 14.dp,
                    )
                }
                Text(
                    text = label,
                    style = typography.metaMedium,
                    color = colors.fgSecondary,
                )
                if (retry.summary.isNotBlank()) {
                    Text(
                        text = retry.summary,
                        style = typography.meta,
                        color = colors.fgMuted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                } else {
                    Spacer(Modifier.weight(1f))
                }
                if (detail.isNotEmpty()) {
                    Box(
                        modifier = Modifier.heightIn(min = firstLineHeight),
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitDisclosureChevron(
                            expanded = expanded,
                            tint = colors.fgMuted,
                            size = 13.dp,
                            label = "retry_notice_chevron",
                        )
                    }
                }
            }
            if (expanded && detail.isNotEmpty()) {
                HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
                SelectionContainer {
                    Text(
                        text = detail,
                        style = typography.code,
                        color = colors.fgSecondary,
                        modifier = Modifier.padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                    )
                }
            }
        }
        return
    }

    if (retry != null) {
        val badgeText = retry.maxAttempts?.let { "${retry.attempt}/$it" } ?: "#${retry.attempt}"
        val detail = retry.detail.trim()
        Row(
            modifier = modifier
                .fillMaxWidth()
                .clip(shape)
                .background(if (isErr) colors.diffRemovedBg else colors.subtleFill, shape)
                .border(
                    OrbitSpacing.hairline,
                    if (isErr) colors.dangerRemoved.copy(alpha = 0.45f) else colors.hairline,
                    shape,
                )
                .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            verticalAlignment = Alignment.Top,
        ) {
            val firstLineHeight = with(LocalDensity.current) { typography.meta.lineHeight.toDp() }
            Box(
                modifier = Modifier.heightIn(min = firstLineHeight),
                contentAlignment = Alignment.Center,
            ) {
                OrbitLucideIcon(
                    iconRes = if (isErr) OrbitLucideIcons.TriangleAlert else OrbitLucideIcons.RotateCw,
                    contentDescription = null,
                    tint = if (isErr) colors.dangerRemoved else colors.warning,
                    size = 14.dp,
                )
            }
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = retry.summary.ifBlank { notice.message },
                        style = typography.metaMedium,
                        color = if (isErr) colors.dangerRemoved else colors.fgPrimary,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    Text(
                        text = badgeText,
                        style = typography.code,
                        color = colors.fgSecondary,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(colors.canvas, CircleShape)
                            .padding(horizontal = 6.dp, vertical = 1.dp),
                    )
                }
                if (detail.isNotEmpty()) {
                    SelectionContainer {
                        Text(
                            text = detail,
                            style = typography.meta,
                            color = colors.fgSecondary,
                        )
                    }
                }
            }
        }
        return
    }

    Row(
        modifier = modifier
            .fillMaxWidth()
            .clip(shape)
            .background(if (isErr) colors.diffRemovedBg else colors.subtleFill, shape)
            .border(
                OrbitSpacing.hairline,
                if (isErr) colors.dangerRemoved.copy(alpha = 0.45f) else colors.hairline,
                shape,
            )
            .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        verticalAlignment = Alignment.Top,
    ) {
        val firstLineHeight = with(LocalDensity.current) { typography.meta.lineHeight.toDp() }
        Box(
            modifier = Modifier.heightIn(min = firstLineHeight),
            contentAlignment = Alignment.Center,
        ) {
            OrbitLucideIcon(
                iconRes = if (isErr) OrbitLucideIcons.TriangleAlert else OrbitLucideIcons.Info,
                contentDescription = null,
                tint = if (isErr) colors.dangerRemoved else colors.fgSecondary,
                size = 14.dp,
            )
        }
        SelectionContainer {
            Text(
                text = notice.message,
                style = typography.meta,
                color = if (isErr) colors.dangerRemoved else colors.fgSecondary,
            )
        }
    }
}

@Composable
fun BreathingDot(
    color: Color,
    modifier: Modifier = Modifier,
) {
    val ambientActive = rememberAmbientMotionActive()
    if (!ambientActive) {
        Box(
            modifier = modifier
                .size(6.dp)
                .graphicsLayer { alpha = 0.85f }
                .background(color, CircleShape),
        )
        return
    }
    val transition = rememberInfiniteTransition(label = "orbit_breathing")
    val animatedAlphaState = transition.animateFloat(
        initialValue = 0.35f,
        targetValue = 1.0f,
        animationSpec = infiniteRepeatable(
            animation = tween(durationMillis = 850),
            repeatMode = RepeatMode.Reverse,
        ),
        label = "dot_alpha",
    )
    Box(
        modifier = modifier
            .size(6.dp)
            .graphicsLayer { alpha = animatedAlphaState.value }
            .background(color, CircleShape),
    )
}
