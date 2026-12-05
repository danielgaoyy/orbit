package dev.orbit.android.ui.sheets

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.SystemClock
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.ui.stage.MarkdownBlocks
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuActionRow
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import uniffi.orbit_ffi_uniffi.FfiRichBlock
import uniffi.orbit_ffi_uniffi.parseMarkdownPreview

private const val STREAMING_MARKDOWN_DEBOUNCE_MS = 56L

private val SIDE_QUESTION_QUICK_PROMPTS = listOf(
    "Summarize the current task state and next steps",
    "Explain the latest error or failure concisely",
    "What edge cases or regressions should we watch for?",
    "Summarize the uncommitted git changes",
)

@Immutable
data class SideQuestionStepItem(
    val stepId: String,
    val label: String,
    val status: String = "running",
)

@Immutable
data class SideQuestionEntry(
    val id: String,
    val question: String,
    val answer: String = "",
    val isStreaming: Boolean = true,
    val error: String? = null,
    val requestId: String = "",
    val isCancelled: Boolean = false,
    val steps: List<SideQuestionStepItem> = emptyList(),
    val writeBlocks: List<String> = emptyList(),
    val strategy: String? = null,
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SideQuestionSheet(
    entries: List<SideQuestionEntry>,
    draft: String,
    onDraftChange: (String) -> Unit,
    onAsk: (String) -> Unit,
    onClear: () -> Unit,
    onPromoteToComposer: (SideQuestionEntry) -> Unit,
    onCopiedAnswer: () -> Unit,
    onDismiss: () -> Unit,
    onCancel: () -> Unit = {},
    onPromoteToSession: (Boolean) -> Unit = {},
    onOpen: () -> Unit = {},
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = rememberOrbitHaptics()
    val keyboardController = LocalSoftwareKeyboardController.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val listState = rememberLazyListState()
    var promoteMenuExpanded by remember { mutableStateOf(false) }

    val isStreaming = remember(entries) { entries.any { it.isStreaming } }
    val entryKeys = remember(entries) {
        assignStableUniqueKeys(entries) { entry -> "side_q:${entry.id}" }
    }
    val canSend = draft.trim().isNotEmpty() && !isStreaming

    fun dismissSheet() {
        promoteMenuExpanded = false
        keyboardController?.hide()
        onDismiss()
    }

    fun submitDraft() {
        val q = draft.trim()
        if (q.isEmpty() || isStreaming) return
        haptics.perform(OrbitHapticTier.ACTION)
        keyboardController?.hide()
        onDraftChange("")
        onAsk(q)
    }

    LaunchedEffect(Unit) {
        onOpen()
    }

    LaunchedEffect(entries.size) {
        if (entries.isNotEmpty()) {
            listState.animateScrollToItem(entries.lastIndex)
        }
    }

    ModalBottomSheet(
        onDismissRequest = { dismissSheet() },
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
                title = stringResource(R.string.nav_side_question),
                leadingIconRes = OrbitLucideIcons.MessageCircleQuestion,
                onClose = { dismissSheet() },
                actions = {
                    if (entries.isNotEmpty()) {
                        Box {
                            OrbitToolSheetIconButton(
                                iconRes = OrbitLucideIcons.ArrowUpRight,
                                contentDescription = "Promote to session",
                                active = promoteMenuExpanded,
                                tint = colors.primary,
                                onClick = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    promoteMenuExpanded = true
                                },
                            )
                            OrbitCompactDropdownMenu(
                                expanded = promoteMenuExpanded,
                                onDismissRequest = { promoteMenuExpanded = false },
                                width = 264.dp,
                            ) {
                                OrbitMenuActionRow(
                                    title = "Promote (Same Directory)",
                                    lucideIconRes = OrbitLucideIcons.Folder,
                                    onClick = {
                                        promoteMenuExpanded = false
                                        keyboardController?.hide()
                                        onPromoteToSession(false)
                                        onDismiss()
                                    },
                                )
                                OrbitMenuActionRow(
                                    title = "Promote (New Git Worktree)",
                                    lucideIconRes = OrbitLucideIcons.GitBranch,
                                    onClick = {
                                        promoteMenuExpanded = false
                                        keyboardController?.hide()
                                        onPromoteToSession(true)
                                        onDismiss()
                                    },
                                )
                            }
                        }
                        OrbitToolSheetIconButton(
                            iconRes = OrbitLucideIcons.Trash2,
                            contentDescription = "Clear side questions",
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onClear()
                            },
                        )
                    }
                },
            )

            LazyColumn(
                state = listState,
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth(),
                contentPadding = PaddingValues(
                    start = OrbitSpacing.lg,
                    end = OrbitSpacing.lg,
                    top = OrbitSpacing.md,
                    bottom = OrbitSpacing.lg,
                ),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
            ) {
                if (entries.isEmpty()) {
                    item(key = "side_q_empty", contentType = "empty") {
                        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                Text(
                                    text = "Ask without interrupting",
                                    style = typography.bodySemiBold,
                                    color = colors.fgPrimary,
                                    modifier = Modifier.semantics { heading() },
                                )
                                Text(
                                    text = "Side thread with full session context. Inspects code and runs checks without polluting or blocking your main agent run.",
                                    style = typography.subhead,
                                    color = colors.fgSecondary,
                                )
                            }

                            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                OrbitToolSheetSectionHeader(title = "Quick Prompts")

                                // 12.dp horizontal padding + 16.dp icon + 8.dp spacing = 36.dp
                                OrbitGroupedInsetCard(contentPadding = PaddingValues(0.dp)) {
                                    SIDE_QUESTION_QUICK_PROMPTS.forEachIndexed { idx, prompt ->
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = OrbitSpacing.touchTarget)
                                                .clickable(role = Role.Button) {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    keyboardController?.hide()
                                                    onAsk(prompt)
                                                }
                                                .padding(horizontal = OrbitSpacing.md, vertical = 12.dp),
                                            verticalAlignment = Alignment.Top,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.Sparkles,
                                                contentDescription = null,
                                                tint = colors.fgSecondary,
                                                size = OrbitSpacing.iconSm,
                                                modifier = Modifier.padding(top = 1.dp),
                                            )
                                            Text(
                                                text = prompt,
                                                style = typography.subhead,
                                                color = colors.fgPrimary,
                                                modifier = Modifier.weight(1f),
                                            )
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.ArrowUpRight,
                                                contentDescription = null,
                                                tint = colors.fgMuted,
                                                size = 14.dp,
                                                modifier = Modifier.padding(top = 2.dp),
                                            )
                                        }
                                        if (idx < SIDE_QUESTION_QUICK_PROMPTS.lastIndex) {
                                            HorizontalDivider(
                                                modifier = Modifier.padding(start = 36.dp),
                                                thickness = OrbitSpacing.hairline,
                                                color = colors.hairline,
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else {
                    itemsIndexed(
                        items = entries,
                        key = { idx, _ -> entryKeys[idx] },
                        contentType = { _, _ -> "entry" },
                    ) { _, entry ->
                        SideQuestionCard(
                            entry = entry,
                            onCopy = {
                                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                cm?.setPrimaryClip(ClipData.newPlainText("side_question_answer", entry.answer))
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onCopiedAnswer()
                            },
                            onPromote = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                keyboardController?.hide()
                                onPromoteToComposer(entry)
                                onDismiss()
                            },
                            onPromoteToSession = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                keyboardController?.hide()
                                onPromoteToSession(false)
                                onDismiss()
                            },
                        )
                    }
                }
            }

            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            // Input bar
            val inputPlaceholder = "Ask a read-only side question…"
            val inputShape = RoundedCornerShape(22.dp)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(colors.groupedCanvas)
                    .padding(start = OrbitSpacing.lg, end = OrbitSpacing.md, top = OrbitSpacing.sm, bottom = OrbitSpacing.sm),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            ) {
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = 44.dp)
                        .clip(inputShape)
                        .background(colors.elevated, inputShape)
                        .border(OrbitSpacing.hairline, colors.borderDefault, inputShape)
                        .padding(horizontal = 14.dp, vertical = 10.dp),
                    contentAlignment = Alignment.CenterStart,
                ) {
                    if (draft.isEmpty()) {
                        Text(
                            text = inputPlaceholder,
                            style = typography.body,
                            color = colors.fgMuted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    BasicTextField(
                        value = draft,
                        onValueChange = onDraftChange,
                        textStyle = typography.body.copy(color = colors.fgPrimary),
                        cursorBrush = SolidColor(colors.primary),
                        maxLines = 4,
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                        keyboardActions = KeyboardActions(onSend = { submitDraft() }),
                        modifier = Modifier
                            .fillMaxWidth()
                            .semantics {
                                contentDescription = inputPlaceholder
                            },
                    )
                }

                if (isStreaming) {
                    FilledTonalIconButton(
                        onClick = {
                            haptics.perform(OrbitHapticTier.WARNING)
                            keyboardController?.hide()
                            onCancel()
                        },
                        shape = CircleShape,
                        colors = IconButtonDefaults.filledTonalIconButtonColors(
                            containerColor = colors.dangerBg,
                            contentColor = colors.dangerRemoved,
                        ),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Square,
                            contentDescription = stringResource(R.string.composer_delivery_stop_only),
                            size = 13.dp,
                        )
                    }
                } else {
                    FilledTonalIconButton(
                        onClick = { submitDraft() },
                        enabled = canSend,
                        shape = CircleShape,
                        colors = IconButtonDefaults.filledTonalIconButtonColors(
                            containerColor = colors.primary,
                            contentColor = colors.onPrimary,
                            disabledContainerColor = colors.tonalContainer,
                            disabledContentColor = colors.fgMuted,
                        ),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.ArrowUp,
                            contentDescription = stringResource(R.string.composer_send),
                            size = 18.dp,
                        )
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun SideQuestionCard(
    entry: SideQuestionEntry,
    onCopy: () -> Unit,
    onPromote: () -> Unit,
    onPromoteToSession: () -> Unit = {},
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography

    OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
        Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
            Row(
                verticalAlignment = Alignment.Top,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Box(
                    modifier = Modifier
                        .defaultMinSize(minWidth = 22.dp, minHeight = 22.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill, CircleShape)
                        .padding(horizontal = 5.dp, vertical = 2.dp)
                        .clearAndSetSemantics {},
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = "Q",
                        style = typography.metaSemiBold,
                        color = colors.fgPrimary,
                        maxLines = 1,
                    )
                }
                Text(
                    text = entry.question,
                    style = typography.subheadSemiBold,
                    color = colors.fgPrimary,
                    modifier = Modifier.weight(1f),
                )
            }

            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            if (entry.steps.isNotEmpty()) {
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    entry.steps.forEach { step ->
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            when (step.status) {
                                "running" -> CircularProgressIndicator(
                                    modifier = Modifier.size(10.dp),
                                    strokeWidth = 1.5.dp,
                                    color = colors.fgSecondary,
                                )
                                "failed" -> OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.TriangleAlert,
                                    contentDescription = null,
                                    tint = colors.dangerRemoved,
                                    size = 12.dp,
                                )
                                else -> Text(
                                    text = if (step.status == "blocked") "!" else "·",
                                    style = typography.metaSemiBold,
                                    color = if (step.status == "blocked") colors.dangerRemoved else colors.fgMuted,
                                )
                            }
                            Text(
                                text = step.label,
                                style = typography.meta,
                                color = colors.fgSecondary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }
            }

            when {
                !entry.error.isNullOrBlank() -> {
                    Row(
                        verticalAlignment = Alignment.Top,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.TriangleAlert,
                            contentDescription = null,
                            tint = colors.dangerRemoved,
                            size = 15.dp,
                            modifier = Modifier.padding(top = 1.dp),
                        )
                        Text(
                            text = entry.error,
                            style = typography.meta,
                            color = colors.dangerRemoved,
                            modifier = Modifier.weight(1f),
                        )
                    }
                }
                entry.answer.isEmpty() && entry.isStreaming -> {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        modifier = Modifier.padding(vertical = 4.dp),
                    ) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(13.dp),
                            strokeWidth = 1.8.dp,
                            color = colors.fgSecondary,
                        )
                        Text(
                            text = stringResource(R.string.stage_w1_thinking_active),
                            style = typography.meta,
                            color = colors.fgMuted,
                        )
                    }
                }
                else -> {
                    var lastParsedAtMs by remember(entry.id) { mutableLongStateOf(0L) }
                    val parsed by produceState<List<FfiRichBlock>>(
                        initialValue = emptyList(),
                        key1 = entry.answer,
                        key2 = entry.isStreaming,
                    ) {
                        if (entry.answer.isEmpty()) {
                            value = emptyList()
                            lastParsedAtMs = 0L
                            return@produceState
                        }
                        if (entry.isStreaming) {
                            val elapsed = SystemClock.elapsedRealtime() - lastParsedAtMs
                            val waitMs = STREAMING_MARKDOWN_DEBOUNCE_MS - elapsed
                            if (waitMs > 0L) {
                                delay(waitMs)
                            }
                        }
                        value = withContext(Dispatchers.Default) {
                            runCatching { parseMarkdownPreview(entry.answer, entry.isStreaming) }
                                .getOrDefault(emptyList())
                        }
                        lastParsedAtMs = SystemClock.elapsedRealtime()
                    }
                    MarkdownBlocks(
                        blocks = parsed,
                        fallbackText = entry.answer,
                        cacheKeyPrefix = "side_q:${entry.id}",
                        isStreaming = entry.isStreaming,
                    )
                    if (entry.isStreaming) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(11.dp),
                                strokeWidth = 1.6.dp,
                                color = colors.fgMuted,
                            )
                            Text(
                                text = "Streaming…",
                                style = typography.meta,
                                color = colors.fgMuted,
                            )
                        }
                    }
                }
            }

            if (entry.writeBlocks.isNotEmpty()) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(8.dp))
                        .background(colors.subtleFill)
                        .padding(horizontal = OrbitSpacing.sm, vertical = OrbitSpacing.sm),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    Text(
                        text = entry.writeBlocks.joinToString(" · "),
                        style = typography.meta,
                        color = colors.fgSecondary,
                    )
                    Box(
                        modifier = Modifier
                            .minimumInteractiveComponentSize()
                            .clip(RoundedCornerShape(8.dp))
                            .clickable(role = Role.Button, onClick = onPromoteToSession)
                            .padding(horizontal = 8.dp, vertical = 6.dp),
                        contentAlignment = Alignment.CenterStart,
                    ) {
                        Text(
                            text = "Promote to Session to Edit",
                            style = typography.metaSemiBold,
                            color = colors.primary,
                        )
                    }
                }
            }

            if (entry.isCancelled) {
                Text(
                    text = stringResource(R.string.wave1_shell_sidebar_status_stopped),
                    style = typography.meta,
                    color = colors.fgMuted,
                )
            }

            if (!entry.isStreaming && entry.answer.isNotBlank()) {
                FlowRow(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Row(
                        modifier = Modifier
                            .minimumInteractiveComponentSize()
                            .clip(RoundedCornerShape(8.dp))
                            .clickable(role = Role.Button, onClick = onCopy)
                            .padding(horizontal = 8.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Copy,
                            contentDescription = null,
                            tint = colors.fgSecondary,
                            size = 13.dp,
                        )
                        Text(
                            text = stringResource(R.string.nav_copy),
                            style = typography.metaMedium,
                            color = colors.fgSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }

                    Row(
                        modifier = Modifier
                            .minimumInteractiveComponentSize()
                            .clip(RoundedCornerShape(8.dp))
                            .clickable(role = Role.Button, onClick = onPromote)
                            .padding(horizontal = 8.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.CornerDownRight,
                            contentDescription = null,
                            tint = colors.primary,
                            size = 14.dp,
                        )
                        Text(
                            text = "Send to Main Chat",
                            style = typography.metaSemiBold,
                            color = colors.primary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        }
    }
}
