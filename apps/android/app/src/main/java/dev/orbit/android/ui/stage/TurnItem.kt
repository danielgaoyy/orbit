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
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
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
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.previewRewindAgentParity
import dev.orbit.android.store.rewindAgentParity
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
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

internal fun canRenderAgentMessageBlocks(message: FfiTimelineItem.AgentMessage): Boolean {
    if (message.blocks.isEmpty()) return false
    val cleanBody = message.cleanText
    if (cleanBody == null || cleanBody.trim() == message.text.trim()) return true
    if (message.kind == FfiAgentMessageKind.DIRECT_MESSAGE && message.permissionContext == null) {
        val firstBlock = message.blocks.firstOrNull()
        val firstText = when (firstBlock) {
            is FfiRichBlock.Paragraph -> firstBlock.spans.firstOrNull()?.text.orEmpty()
            is FfiRichBlock.Heading -> firstBlock.spans.firstOrNull()?.text.orEmpty()
            is FfiRichBlock.BlockQuote -> firstBlock.spans.firstOrNull()?.text.orEmpty()
            is FfiRichBlock.ListItem -> firstBlock.spans.firstOrNull()?.text.orEmpty()
            else -> ""
        }
        return !startsWithOrbitProtocolEnvelope(firstText)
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

internal fun cleanLegacyPromptText(rawText: String): Pair<String, String?> {
    var working = rawText.replace(LEGACY_WORKFLOW_BLOCK_REGEX, "").trim()

    val markers = listOf(
        "Attached image file:",
        "Referenced workspace files:",
        "Working Tree Diff:",
        "Staged Diff:",
        "Active terminal output:",
        "Reference `",
        "Quoted diff lines:",
        "Quoted assistant context:",
    )
    if (markers.any { working.startsWith(it) } && working.contains("\n\n")) {
        val userTagStart = working.indexOf("<USER_REQUEST>")
        working = if (userTagStart >= 0) {
            working.substring(userTagStart)
                .removePrefix("<USER_REQUEST>")
                .removeSuffix("</USER_REQUEST>")
                .trim()
        } else {
            val segments = working.split(Regex("""\n\n(?![`>-])"""))
            segments.lastOrNull { seg ->
                val s = seg.trim()
                s.isNotEmpty() && markers.none { s.startsWith(it) } && !s.startsWith("```")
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

@Composable
internal fun StageCompactionDividerRow(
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
            style = typography.subheadMedium,
            color = colors.fgSecondary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

/**
 * User prompt bubble with:
 * - Right-aligned 56dp thumbnail gallery strip ABOVE the bubble (`H-16`)
 * - Clickable file context badges (`H-14`)
 * - 8-line fold + bottom fade + Show more / Show less
 * - Quiet right-aligned action bar BELOW the bubble: Timestamp + Copy + Undo/Rewind (`H-15`)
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
    onOpenImageGallery: ((items: List<PromptGalleryItem>, initialIndex: Int) -> Unit)? = null,
    onOpenFileBadge: ((path: String) -> Unit)? = null,
    onCopyPrompt: ((String) -> Unit)? = null,
    onRequestRewind: ((seq: ULong, promptText: String) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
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
        if (prompt.displayText.isNotEmpty() ||
            prompt.slashDirective != null ||
            prompt.inferredBadges.isNotEmpty() ||
            startsWithOrbitProtocolEnvelope(prompt.text)
        ) {
            prompt.displayText to prompt.slashDirective
        } else {
            cleanLegacyPromptText(prompt.text)
        }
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
    val hairlineColor = if (colors.isDark) {
        Color.White.copy(alpha = 0.09f)
    } else {
        Color.Black.copy(alpha = 0.075f)
    }
    val timestampSecs = (prompt.timestampMs ?: 0L) / 1000L
    val relTime = remember(timestampSecs) {
        if (timestampSecs > 0L) OrbitFormatters.relativeTimeLabel(timestampSecs) else ""
    }
    val copyPayload = remember(slashLabel, cleanBody) {
        listOfNotNull(slashLabel, cleanBody.takeIf { it.isNotEmpty() }).joinToString(" ").trim()
    }

    Column(
        modifier = modifier.fillMaxWidth(),
        horizontalAlignment = Alignment.End,
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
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
                                val fileTarget = if (badge.kind == "file") {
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
                        Text(
                            text = stringResource(
                                if (expanded) R.string.stage_w1_show_less else R.string.stage_w1_show_more
                            ),
                            style = typography.metaMedium,
                            color = colors.fgSecondary,
                            modifier = Modifier
                                .clip(RoundedCornerShape(6.dp))
                                .clickable { expanded = !expanded }
                                .padding(vertical = 2.dp),
                        )
                    }
                }
            }
        }

        // 3. Quiet right-aligned metadata & action bar BELOW bubble: Timestamp + Copy + Undo (`H-15`)
        val canCopy = copyPayload.isNotEmpty()
        val canRewind = showRewindAction && anchorSeq > 0uL && onRequestRewind != null
        if (relTime.isNotEmpty() || canCopy || canRewind) {
            Row(
                horizontalArrangement = Arrangement.spacedBy(2.dp),
                verticalAlignment = Alignment.CenterVertically,
                modifier = Modifier.padding(end = 4.dp),
            ) {
                if (relTime.isNotEmpty()) {
                    Text(
                        text = relTime,
                        style = typography.meta,
                        color = colors.fgMuted,
                        modifier = Modifier.padding(end = 4.dp),
                    )
                }
                if (canCopy) {
                    Box(
                        modifier = Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .clickable {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                if (onCopyPrompt != null) {
                                    onCopyPrompt(copyPayload)
                                } else {
                                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                    cm?.setPrimaryClip(ClipData.newPlainText("user_prompt", copyPayload))
                                }
                                copied = true
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                            contentDescription = stringResource(R.string.nav_copy),
                            tint = if (copied) colors.directAdded else colors.fgMuted,
                            size = 13.dp,
                        )
                    }
                }
                if (canRewind) {
                    Box(
                        modifier = Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .clickable {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                onRequestRewind?.invoke(anchorSeq, copyPayload)
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Undo2,
                            contentDescription = stringResource(R.string.stage_w1_undo_to_here),
                            tint = colors.fgMuted,
                            size = 13.dp,
                        )
                    }
                }
            }
        }
    }
}

/**
 * Left-aligned recessed hairline directive card for incoming inter-agent / Personal Agent
 * direct messages (never right-aligned human user bubbles).
 */
@Composable
internal fun DelegatedPromptBubbleRow(
    message: FfiTimelineItem.AgentMessage,
    onOpenSourceAgent: ((hostId: String, agentId: String) -> Unit)? = null,
    currentHostId: String? = null,
    onInterruptDeliver: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    val sourceTitle = (message.displaySourceTitle ?: message.sourceTitle)?.trim().orEmpty()
    val sourceAgentId = (message.displaySourceAgentId ?: message.sourceAgentId)?.takeIf { it.isNotBlank() }
    val targetHostId = (message.displaySourceHostId ?: message.sourceHostId)?.takeIf { it.isNotBlank() } ?: currentHostId
    val cleanBody = message.cleanText
    val useRawBlocks = canRenderAgentMessageBlocks(message)
    val resolvedBody = cleanBody ?: message.text
    val isLong = remember(resolvedBody) {
        resolvedBody.length > 240 || resolvedBody.count { it == '\n' } >= 4
    }
    var expanded by rememberSaveable(message.messageId) { mutableStateOf(false) }
    var copied by remember(message.messageId) { mutableStateOf(false) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500L)
            copied = false
        }
    }

    val cardShape = RoundedCornerShape(10.dp)
    val timestampSecs = (message.timestampMs ?: 0L) / 1000L
    val relTime = remember(timestampSecs) {
        if (timestampSecs > 0L) OrbitFormatters.relativeTimeLabel(timestampSecs) else ""
    }

    Surface(
        shape = cardShape,
        color = colors.subtleFill,
        tonalElevation = 0.dp,
        shadowElevation = 0.dp,
        modifier = modifier
            .fillMaxWidth()
            .border(OrbitSpacing.hairline, colors.hairline, cardShape),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 12.dp, vertical = 8.dp),
            horizontalAlignment = Alignment.Start,
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Row(
                    modifier = Modifier
                        .weight(1f)
                        .clip(RoundedCornerShape(6.dp))
                        .then(
                            if (sourceAgentId != null && !targetHostId.isNullOrBlank() && onOpenSourceAgent != null) {
                                Modifier.clickable {
                                    haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                    onOpenSourceAgent(targetHostId, sourceAgentId)
                                }
                            } else {
                                Modifier
                            }
                        )
                        .padding(vertical = 2.dp),
                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Bot,
                        contentDescription = null,
                        tint = colors.fgMuted,
                        size = 12.dp,
                    )
                    Text(
                        text = if (sourceTitle.isNotEmpty()) {
                            stringResource(R.string.stage_w1_from_source, sourceTitle)
                        } else {
                            stringResource(R.string.stage_lineage_subagents)
                        },
                        style = typography.metaMedium,
                        color = colors.fgSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }

                if (resolvedBody.isNotBlank()) {
                    Box(
                        modifier = Modifier
                            .size(26.dp)
                            .clip(CircleShape)
                            .clickable {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                cm?.setPrimaryClip(ClipData.newPlainText("delegated_directive", resolvedBody))
                                copied = true
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                            contentDescription = stringResource(R.string.nav_copy),
                            tint = if (copied) colors.directAdded else colors.fgMuted,
                            size = 12.dp,
                        )
                    }
                }

                if (isLong) {
                    Box(
                        modifier = Modifier
                            .size(26.dp)
                            .clip(CircleShape)
                            .clickable {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                expanded = !expanded
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (expanded) OrbitLucideIcons.ChevronDown else OrbitLucideIcons.ChevronRight,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 13.dp,
                        )
                    }
                }
            }

            if (isLong && !expanded) {
                Text(
                    text = resolvedBody,
                    style = typography.body,
                    color = colors.fgSecondary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier
                        .fillMaxWidth()
                        .clickable { expanded = true },
                )
            } else {
                MarkdownBlocks(
                    blocks = if (useRawBlocks) message.blocks else emptyList(),
                    fallbackText = resolvedBody,
                    textColor = colors.fgSecondary,
                )
            }

            if (message.deliveryStatus != null || relTime.isNotEmpty()) {
                Row(
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    message.deliveryStatus?.let { status ->
                        val statusLabel = when (status) {
                            FfiAgentMessageDeliveryStatus.QUEUED -> R.string.stage_delivery_queued
                            FfiAgentMessageDeliveryStatus.DISPATCHED -> R.string.stage_delivery_dispatched
                            FfiAgentMessageDeliveryStatus.SETTLED -> R.string.stage_delivery_settled
                            FfiAgentMessageDeliveryStatus.DROPPED -> R.string.stage_delivery_dropped
                        }
                        Text(
                            text = stringResource(statusLabel),
                            style = typography.meta,
                            color = if (status == FfiAgentMessageDeliveryStatus.DROPPED) colors.dangerRemoved else colors.fgMuted,
                        )
                        if (status == FfiAgentMessageDeliveryStatus.QUEUED && onInterruptDeliver != null) {
                            Text(
                                text = stringResource(R.string.stage_interrupt_deliver),
                                style = typography.metaMedium,
                                color = colors.primary,
                                modifier = Modifier
                                    .clip(RoundedCornerShape(6.dp))
                                    .clickable(onClick = onInterruptDeliver)
                                    .padding(horizontal = 4.dp, vertical = 2.dp),
                            )
                        }
                    }
                    if (relTime.isNotEmpty()) {
                        Text(
                            text = relTime,
                            style = typography.meta,
                            color = colors.fgMuted,
                        )
                    }
                }
            }
        }
    }
}

/**
 * Confirmation dialog for Prompt Undo/Rewind (`H-15`):
 * fetches `store.previewRewindAgentParity`, shows affected workspace files + conflict warnings,
 * and lets the user choose `Undo messages` or `Undo & restore files`, restoring the original
 * prompt text into Composer.
 */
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
                                        overflow = TextOverflow.Ellipsis,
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
            Row(horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs)) {
                TextButton(
                    enabled = !executing,
                    onClick = { executeRewind(restoreFiles = false) },
                ) {
                    Text(
                        text = stringResource(R.string.stage_w1_rewind_messages_only),
                        color = if (affectedFiles.isNotEmpty()) colors.fgPrimary else colors.primary,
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
    val haptics = LocalHapticFeedback.current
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
            .clip(shape)
            .background(colors.subtleFill, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape)
            .then(
                if (onClick != null) {
                    Modifier.clickable {
                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        onClick()
                    }
                } else {
                    Modifier
                }
            )
            .padding(horizontal = 6.dp, vertical = 2.dp),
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
            overflow = TextOverflow.Ellipsis,
        )
    }
}

@Composable
internal fun StageTurnFooterRow(
    row: StageDisplayRow.TurnFooter,
    onCopy: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = LocalHapticFeedback.current
    var copied by remember(row.stableKey) { mutableStateOf(false) }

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

    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(top = 2.dp),
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (row.replyText.isNotBlank()) {
            Box(
                modifier = Modifier
                    .size(28.dp)
                    .clip(CircleShape)
                    .clickable {
                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        onCopy(row.replyText)
                        copied = true
                    },
                contentAlignment = Alignment.Center,
            ) {
                OrbitLucideIcon(
                    iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                    contentDescription = stringResource(R.string.nav_copy),
                    tint = if (copied) colors.directAdded else colors.fgMuted,
                    size = 14.dp,
                )
            }
        }
        if (relTime.isNotEmpty()) {
            Text(
                text = relTime,
                style = typography.meta,
                color = colors.fgMuted,
            )
        }
    }
}

/**
 * Single-thought 1-tap direct expand row (`H-17`): skips any redundant outer wrapper and reveals
 * the thought text directly on tap, with a live elapsed timer while streaming.
 */
@Composable
internal fun StageThinkingRow(
    row: StageDisplayRow.Thinking,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = LocalHapticFeedback.current
    var expanded by rememberSaveable(row.stableKey) { mutableStateOf(false) }
    val hasBody = row.item.text.isNotBlank()

    var liveElapsedSec by remember(row.stableKey, row.isActive, row.startedAtMs) {
        val initial = if (row.isActive && row.startedAtMs > 0L) {
            ((System.currentTimeMillis() - row.startedAtMs) / 1000L).coerceAtLeast(0L)
        } else {
            0L
        }
        mutableLongStateOf(initial)
    }
    LaunchedEffect(row.stableKey, row.isActive, row.startedAtMs) {
        if (!row.isActive) return@LaunchedEffect
        val baseStart = if (row.startedAtMs > 0L) row.startedAtMs else System.currentTimeMillis()
        while (true) {
            liveElapsedSec = ((System.currentTimeMillis() - baseStart) / 1000L).coerceAtLeast(0L)
            delay(1000L)
        }
    }

    val chevronRotation by animateFloatAsState(
        targetValue = if (expanded) 90f else 0f,
        animationSpec = tween(durationMillis = 160),
        label = "single_think_chevron",
    )

    val label = when {
        row.isActive -> {
            val base = stringResource(R.string.stage_w1_thinking_active)
            if (liveElapsedSec > 0L) "$base ${formatElapsedDurationSec(liveElapsedSec)}" else base
        }
        row.thoughtDurationMs >= 1000L -> stringResource(
            R.string.stage_w1_thought_for,
            formatElapsedDurationSec(row.thoughtDurationMs / 1000L),
        )
        row.item.headline.isNotBlank() -> row.item.headline
        else -> stringResource(R.string.stage_w1_thought_about_it)
    }

    Column(modifier = modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .clip(RoundedCornerShape(8.dp))
                .clickable(enabled = hasBody) {
                    haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                    expanded = !expanded
                }
                .padding(vertical = 4.dp, horizontal = 2.dp),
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
            Text(
                text = label,
                style = typography.subheadMedium,
                color = colors.fgSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            if (hasBody) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.ChevronRight,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 14.dp,
                    modifier = Modifier.rotate(chevronRotation),
                )
            }
        }

        if (hasBody) {
            AnimatedVisibility(
                visible = expanded,
                enter = expandVertically(expandFrom = Alignment.Top) + fadeIn(tween(150)),
                exit = shrinkVertically(shrinkTowards = Alignment.Top) + fadeOut(tween(120)),
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(top = OrbitSpacing.xs)
                        .height(IntrinsicSize.Min),
                ) {
                    Spacer(modifier = Modifier.width(6.dp))
                    Box(
                        modifier = Modifier
                            .width(1.dp)
                            .fillMaxHeight()
                            .background(colors.hairline),
                    )
                    Spacer(modifier = Modifier.width(OrbitSpacing.md))
                    SelectionContainer(modifier = Modifier.weight(1f)) {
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
}

/**
 * Collapsible step-group disclosure row (`H-17`):
 * - `Worked for X` / `Thought for X` / natural summary
 * - Appends `%d failed` ONLY for `countTrailingUnrecoveredFailures` (`row.unrecoveredFailureCount`)
 * - Never auto-expands old folded steps on streaming updates (`userExpandState` keyed by `row.stableKey`)
 * - `Show N earlier steps` fold toggle when steps exceed `threshold` (12 -> show recent 8)
 */
@Composable
internal fun StageStepGroupRow(
    row: StageDisplayRow.StepGroup,
    activeCwd: String,
    describeStep: suspend (FfiTimelineItem) -> FfiToolStepDescriptor?,
    onOpenDiffFile: (String) -> Unit,
    onQuoteDiffLine: (path: String, lineLabel: String, content: String) -> Unit,
    onInterruptDeliver: (() -> Unit)? = null,
    currentHostId: String? = null,
    onOpenSourceAgent: ((hostId: String, agentId: String) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = LocalHapticFeedback.current

    // 0 = untouched, 1 = user expanded, -1 = user collapsed; keyed by globally stable row key.
    var userExpandState by rememberSaveable(row.stableKey) { mutableIntStateOf(0) }
    var earlierStepsRevealed by rememberSaveable("${row.stableKey}:earlier") { mutableStateOf(false) }

    val effectiveExpanded = resolveStepGroupEffectiveExpanded(
        userExpandState = userExpandState,
        autoOpenForError = row.autoOpenForError,
    )

    var liveElapsedSec by remember(row.stableKey, row.isActive, row.startedAtMs) {
        val initial = if (row.isActive && row.startedAtMs > 0L) {
            ((System.currentTimeMillis() - row.startedAtMs) / 1000L).coerceAtLeast(0L)
        } else {
            0L
        }
        mutableLongStateOf(initial)
    }
    LaunchedEffect(row.stableKey, row.isActive, row.startedAtMs) {
        if (!row.isActive) return@LaunchedEffect
        val baseStart = if (row.startedAtMs > 0L) row.startedAtMs else System.currentTimeMillis()
        while (true) {
            liveElapsedSec = ((System.currentTimeMillis() - baseStart) / 1000L).coerceAtLeast(0L)
            delay(1000L)
        }
    }

    val thoughtOnly = remember(row.items) { isThoughtOnlyStepGroup(row.items) }
    val baseLabel = when {
        row.isActive -> {
            val raw = if (thoughtOnly) {
                stringResource(R.string.stage_w1_thinking_active)
            } else {
                row.workSummaryLiveLabel.ifBlank { stringResource(R.string.stage_w1_working) }
            }
            if (liveElapsedSec > 0L) "$raw · ${formatElapsedDurationSec(liveElapsedSec)}" else raw
        }
        thoughtOnly -> {
            if (row.thoughtDurationMs >= 1000L) {
                stringResource(
                    R.string.stage_w1_thought_for,
                    formatElapsedDurationSec(row.thoughtDurationMs / 1000L),
                )
            } else {
                stringResource(R.string.stage_w1_thought_process)
            }
        }
        row.disclosureMode == StepDisclosureMode.WORKED -> {
            if (row.workDurationMs >= 1000L) {
                stringResource(
                    R.string.stage_w1_worked_for,
                    formatElapsedDurationSec(row.workDurationMs / 1000L),
                )
            } else {
                stringResource(R.string.stage_w1_worked)
            }
        }
        else -> {
            row.workSummaryLabel.ifBlank {
                if (row.workDurationMs >= 1000L) {
                    stringResource(
                        R.string.stage_w1_worked_for,
                        formatElapsedDurationSec(row.workDurationMs / 1000L),
                    )
                } else {
                    "${row.items.size} steps"
                }
            }
        }
    }

    val hasUnrecoveredFailure = row.unrecoveredFailureCount > 0
    val failedSuffix = if (hasUnrecoveredFailure && !row.workSummaryIncludesFailure) {
        " · ${stringResource(R.string.stage_w1_failed_count_suffix, row.unrecoveredFailureCount)}"
    } else {
        ""
    }
    val headerLabel = "$baseLabel$failedSuffix"

    val chevronRotation by animateFloatAsState(
        targetValue = if (effectiveExpanded) 90f else 0f,
        animationSpec = tween(durationMillis = 170),
        label = "step_group_chevron",
    )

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
                .clip(RoundedCornerShape(8.dp))
                .clickable {
                    haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                    userExpandState = if (effectiveExpanded) -1 else 1
                }
                .padding(vertical = 4.dp, horizontal = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        ) {
            if (row.isActive) {
                BreathingDot(color = colors.primary)
            } else {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.ChevronRight,
                    contentDescription = null,
                    tint = if (hasUnrecoveredFailure) colors.dangerRemoved else colors.fgMuted,
                    size = 14.dp,
                    modifier = Modifier.rotate(chevronRotation),
                )
            }
            Text(
                text = headerLabel,
                style = typography.subheadMedium,
                color = if (hasUnrecoveredFailure) colors.dangerRemoved else colors.fgSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            if (row.isActive) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.ChevronRight,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 13.dp,
                    modifier = Modifier.rotate(chevronRotation),
                )
            }
        }

        AnimatedVisibility(
            visible = effectiveExpanded,
            enter = expandVertically(expandFrom = Alignment.Top) + fadeIn(tween(150)),
            exit = shrinkVertically(shrinkTowards = Alignment.Top) + fadeOut(tween(120)),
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
                onInterruptDeliver = onInterruptDeliver,
                currentHostId = currentHostId,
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
    onInterruptDeliver: (() -> Unit)? = null,
    currentHostId: String? = null,
    onOpenSourceAgent: ((hostId: String, agentId: String) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = LocalHapticFeedback.current

    Row(
        modifier = modifier
            .fillMaxWidth()
            .height(IntrinsicSize.Min),
    ) {
        Spacer(modifier = Modifier.width(6.dp))
        Box(
            modifier = Modifier
                .width(1.dp)
                .fillMaxHeight()
                .background(colors.hairline)
        )
        Spacer(modifier = Modifier.width(OrbitSpacing.md))
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        ) {
            if (hiddenEarlierCount > 0) {
                val revealShape = RoundedCornerShape(7.dp)
                Row(
                    modifier = Modifier
                        .clip(revealShape)
                        .background(colors.subtleFill, revealShape)
                        .border(OrbitSpacing.hairline, colors.hairline, revealShape)
                        .clickable {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            onRevealEarlier()
                        }
                        .padding(horizontal = 8.dp, vertical = 4.dp),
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
                val autoExpand = shouldAutoExpandToolStep(originalIndex, step, trailingFailureStart)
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
                        onInterruptDeliver = onInterruptDeliver,
                        currentHostId = currentHostId,
                        onOpenSourceAgent = onOpenSourceAgent,
                    )
                }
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
    onInterruptDeliver: (() -> Unit)? = null,
    currentHostId: String? = null,
    onOpenSourceAgent: ((hostId: String, agentId: String) -> Unit)? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = LocalHapticFeedback.current

    when (item) {
        is FfiTimelineItem.AssistantThinking -> {
            var expanded by rememberSaveable(stableKey) { mutableStateOf(false) }
            val hasBody = item.text.isNotBlank()
            Column(modifier = Modifier.fillMaxWidth()) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(6.dp))
                        .clickable(enabled = hasBody) {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            expanded = !expanded
                        }
                        .padding(vertical = 3.dp),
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
                        val rot by animateFloatAsState(
                            targetValue = if (expanded) 90f else 0f,
                            animationSpec = tween(160),
                            label = "think_chevron",
                        )
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.ChevronRight,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 13.dp,
                            modifier = Modifier.rotate(rot),
                        )
                    }
                }

                if (hasBody) {
                    AnimatedVisibility(
                        visible = expanded,
                        enter = expandVertically(expandFrom = Alignment.Top) + fadeIn(tween(140)),
                        exit = shrinkVertically(shrinkTowards = Alignment.Top) + fadeOut(tween(110)),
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
    modifier: Modifier = Modifier,
    isTurnActive: Boolean = true,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = LocalHapticFeedback.current

    val descriptorState by produceState<FfiToolStepDescriptor?>(
        initialValue = item.stepDescriptor,
        key1 = item,
        key2 = activeCwd,
    ) {
        if (value == null) {
            value = describeStep(item)
        }
    }
    val descriptor = descriptorState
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

    Column(modifier = modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(6.dp))
                .clickable(enabled = hasDetails) {
                    haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                    userToggle = if (expanded) -1 else 1
                }
                .padding(vertical = 3.dp),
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
                overflow = TextOverflow.Ellipsis,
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

            if (hasDetails) {
                val rot by animateFloatAsState(
                    targetValue = if (expanded) 90f else 0f,
                    animationSpec = tween(160),
                    label = "tool_chevron",
                )
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.ChevronRight,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 13.dp,
                    modifier = Modifier.rotate(rot),
                )
            }
        }

        if (hasDetails) {
            AnimatedVisibility(
                visible = expanded,
                enter = expandVertically(expandFrom = Alignment.Top) + fadeIn(tween(150)),
                exit = shrinkVertically(shrinkTowards = Alignment.Top) + fadeOut(tween(120)),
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
    val haptics = LocalHapticFeedback.current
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
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.Top,
            ) {
                SelectionContainer(
                    modifier = Modifier
                        .weight(1f)
                        .horizontalScroll(rememberScrollState()),
                ) {
                    Text(
                        text = snippetText,
                        style = typography.code,
                        color = if (colors.isDark) Color(0xFFE6E8EE) else colors.fgPrimary,
                    )
                }
                if (copyPayload.isNotEmpty()) {
                    Box(
                        modifier = Modifier
                            .size(26.dp)
                            .clip(CircleShape)
                            .clickable {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                cm?.setPrimaryClip(ClipData.newPlainText("step_output", copyPayload))
                                copied = true
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                            contentDescription = stringResource(R.string.nav_copy),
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
                .clickable(onClick = onOpenDiffFile)
                .padding(horizontal = OrbitSpacing.sm, vertical = 6.dp),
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
                overflow = TextOverflow.Ellipsis,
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
            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
            SelectionContainer {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .horizontalScroll(rememberScrollState())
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
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .background(bg)
                                .clickable(
                                    enabled = line.kind == FfiDiffLineKind.ADDED || line.kind == FfiDiffLineKind.REMOVED
                                ) {
                                    onQuoteDiffLine(diffFile.path, lineNo, line.content)
                                }
                                .padding(horizontal = OrbitSpacing.sm, vertical = 1.dp),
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
    val haptics = LocalHapticFeedback.current
    var expanded by remember { mutableStateOf(false) }

    val totalAdditions = remember(diffs) { diffs.sumOf { it.additions.toLong() } }
    val totalDeletions = remember(diffs) { diffs.sumOf { it.deletions.toLong() } }
    val shape = RoundedCornerShape(10.dp)

    Column(
        modifier = modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.subtleFill, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape)
            .padding(horizontal = OrbitSpacing.sm, vertical = 6.dp),
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clickable {
                    haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                    if (diffs.size == 1) {
                        onOpenDiffFile(diffs.first().path)
                    } else {
                        expanded = !expanded
                    }
                },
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
                overflow = TextOverflow.Ellipsis,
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
            if (diffs.size > 1) {
                val rot by animateFloatAsState(
                    targetValue = if (expanded) 90f else 0f,
                    animationSpec = tween(160),
                    label = "changes_chevron",
                )
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.ChevronRight,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 14.dp,
                    modifier = Modifier.rotate(rot),
                )
            }
        }

        if (diffs.size > 1) {
            AnimatedVisibility(
                visible = expanded,
                enter = expandVertically(expandFrom = Alignment.Top) + fadeIn(tween(140)),
                exit = shrinkVertically(shrinkTowards = Alignment.Top) + fadeOut(tween(110)),
            ) {
                FlowRow(
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    modifier = Modifier.padding(top = 2.dp),
                ) {
                    diffs.forEach { d ->
                        val pillShape = RoundedCornerShape(7.dp)
                        Row(
                            modifier = Modifier
                                .clip(pillShape)
                                .background(colors.canvas, pillShape)
                                .border(OrbitSpacing.hairline, colors.hairline, pillShape)
                                .clickable { onOpenDiffFile(d.path) }
                                .padding(horizontal = 7.dp, vertical = 3.dp),
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(
                                text = OrbitFormatters.shortPath(d.path),
                                style = typography.code,
                                color = colors.fgPrimary,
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
                            Modifier.clickable { expanded = !expanded }
                        } else {
                            Modifier
                        }
                    )
                    .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                verticalAlignment = Alignment.Top,
            ) {
                val firstLineHeight = with(LocalDensity.current) { typography.meta.lineHeight.toDp() }
                Box(
                    modifier = Modifier.height(firstLineHeight),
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
                        modifier = Modifier.height(firstLineHeight),
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (expanded) OrbitLucideIcons.ChevronDown else OrbitLucideIcons.ChevronRight,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 13.dp,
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
                modifier = Modifier.height(firstLineHeight),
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
            modifier = Modifier.height(firstLineHeight),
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
    val reducedMotion = rememberReducedMotion()
    val alpha = if (reducedMotion) {
        0.85f
    } else {
        val transition = rememberInfiniteTransition(label = "orbit_breathing")
        val animated by transition.animateFloat(
            initialValue = 0.35f,
            targetValue = 1.0f,
            animationSpec = infiniteRepeatable(
                animation = tween(durationMillis = 850),
                repeatMode = RepeatMode.Reverse,
            ),
            label = "dot_alpha",
        )
        animated
    }
    Box(
        modifier = modifier
            .size(6.dp)
            .alpha(alpha)
            .background(color, CircleShape)
    )
}
