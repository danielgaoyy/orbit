package dev.orbit.android.ui.composer

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.ui.theme.OrbitChromeTokens
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitSemanticFileLucideIcon
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import uniffi.orbit_ffi_uniffi.FfiSlashCommand

private enum class QuickContextKind {
    DIFF,
    STAGED,
    TERMINAL,
}

private data class QuickContextOption(
    val kind: QuickContextKind,
    val tag: String,
    val subtitle: String,
)

private val QUICK_CONTEXT_OPTIONS = listOf(
    QuickContextOption(
        kind = QuickContextKind.DIFF,
        tag = "@diff",
        subtitle = "Include uncommitted working tree diff",
    ),
    QuickContextOption(
        kind = QuickContextKind.STAGED,
        tag = "@staged",
        subtitle = "Include staged git index changes",
    ),
    QuickContextOption(
        kind = QuickContextKind.TERMINAL,
        tag = "@terminal",
        subtitle = "Include active PTY terminal output",
    ),
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ContextMentionSheet(
    workspaceFiles: List<String>,
    mentionedFiles: List<String>,
    includeGitDiff: Boolean,
    includeStagedDiff: Boolean,
    includeTerminal: Boolean,
    activeSlashCommand: String?,
    slashCommands: List<FfiSlashCommand> = emptyList(),
    onRequestRefreshFiles: () -> Unit,
    onAddFileMention: (String) -> Unit,
    onToggleGitDiff: () -> Unit,
    onToggleStagedDiff: () -> Unit,
    onToggleTerminal: () -> Unit,
    onSelectSlash: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val keyboardController = LocalSoftwareKeyboardController.current
    // Single-detent LARGE modal sheet parity (`H-34`)
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    var query by remember { mutableStateOf("") }

    LaunchedEffect(Unit) {
        onRequestRefreshFiles()
    }

    val uniqueFiles = remember(workspaceFiles) {
        workspaceFiles.distinct()
    }
    val mentionedSet = remember(mentionedFiles) {
        mentionedFiles.toHashSet()
    }
    val allWorkflowCommands = remember(slashCommands) {
        slashCommands
            .filter { it.id == "plan" || it.id == "review" || it.id == "compact" }
            .distinctBy { it.command }
    }

    val trimmedQuery = query.trim()
    val isSlashQuery = trimmedQuery.startsWith("/")
    val isAtQuery = trimmedQuery.startsWith("@")
    val fileQuery = trimmedQuery.removePrefix("@")
    val workflowQuery = trimmedQuery.removePrefix("/")

    val filteredQuickOptions = remember(trimmedQuery, isSlashQuery, fileQuery) {
        when {
            trimmedQuery.isEmpty() -> QUICK_CONTEXT_OPTIONS
            isSlashQuery -> emptyList()
            fileQuery.isEmpty() -> QUICK_CONTEXT_OPTIONS
            else -> QUICK_CONTEXT_OPTIONS.filter { opt ->
                opt.tag.contains(trimmedQuery, ignoreCase = true) ||
                    opt.tag.removePrefix("@").contains(fileQuery, ignoreCase = true) ||
                    opt.subtitle.contains(fileQuery, ignoreCase = true)
            }
        }
    }

    val filteredWorkflows = remember(allWorkflowCommands, trimmedQuery, isAtQuery, workflowQuery) {
        when {
            trimmedQuery.isEmpty() -> allWorkflowCommands
            isAtQuery -> emptyList()
            workflowQuery.isEmpty() -> allWorkflowCommands
            else -> allWorkflowCommands.filter { wf ->
                wf.command.removePrefix("/").contains(workflowQuery, ignoreCase = true) ||
                    wf.command.contains(trimmedQuery, ignoreCase = true) ||
                    wf.description.contains(workflowQuery, ignoreCase = true)
            }
        }
    }

    val filteredFiles = remember(uniqueFiles, isSlashQuery, fileQuery) {
        when {
            isSlashQuery -> emptyList()
            fileQuery.isEmpty() -> uniqueFiles.take(40)
            else -> uniqueFiles.filter { it.contains(fileQuery, ignoreCase = true) }.take(60)
        }
    }

    val showFilesSection = !isSlashQuery ||
        filteredFiles.isNotEmpty() ||
        (filteredWorkflows.isEmpty() && filteredQuickOptions.isEmpty())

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
                .imePadding()
                .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
        ) {
            Text(
                text = "Context & Workflows",
                style = typography.title,
                color = colors.fgPrimary,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.semantics { heading() },
            )

            // Fuzzy search bar (48dp minimum height, IME Search action, 48dp clear button)
            val searchShape = RoundedCornerShape(OrbitSpacing.md)
            val clearSearchDesc = stringResource(R.string.w2_tools_files_clear_search_a11y)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = OrbitSpacing.touchTarget)
                    .background(colors.code, searchShape)
                    .border(OrbitSpacing.hairline, colors.hairline, searchShape)
                    .padding(
                        start = OrbitSpacing.md,
                        end = if (query.isNotEmpty()) 0.dp else OrbitSpacing.md,
                    ),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Search,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = OrbitSpacing.iconMd,
                )
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .padding(vertical = OrbitSpacing.sm),
                    contentAlignment = Alignment.CenterStart,
                ) {
                    if (query.isEmpty()) {
                        Text(
                            text = "Filter @files or /workflows…",
                            style = typography.body,
                            color = colors.fgMuted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    BasicTextField(
                        value = query,
                        onValueChange = { query = it },
                        textStyle = typography.body.copy(color = colors.fgPrimary),
                        cursorBrush = SolidColor(colors.primary),
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                        keyboardActions = KeyboardActions(
                            onSearch = { keyboardController?.hide() },
                        ),
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
                if (query.isNotEmpty()) {
                    Box(
                        modifier = Modifier
                            .size(OrbitSpacing.touchTarget)
                            .clip(CircleShape)
                            .clickable(
                                role = Role.Button,
                                onClickLabel = clearSearchDesc,
                            ) {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                query = ""
                            }
                            .semantics(mergeDescendants = true) {
                                contentDescription = clearSearchDesc
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.X,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = OrbitSpacing.iconSm,
                        )
                    }
                }
            }

            LazyColumn(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f, fill = false)
                    .heightIn(max = 420.dp),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            ) {
                // @diff / @staged / @terminal quick attachments
                items(
                    items = filteredQuickOptions,
                    key = { "quick:${it.kind.name}" },
                    contentType = { "quick_attach" },
                ) { opt ->
                    val isTerm = opt.kind == QuickContextKind.TERMINAL
                    val isIncluded = when (opt.kind) {
                        QuickContextKind.DIFF -> includeGitDiff
                        QuickContextKind.STAGED -> includeStagedDiff
                        QuickContextKind.TERMINAL -> includeTerminal
                    }
                    val onToggle = when (opt.kind) {
                        QuickContextKind.DIFF -> onToggleGitDiff
                        QuickContextKind.STAGED -> onToggleStagedDiff
                        QuickContextKind.TERMINAL -> onToggleTerminal
                    }
                    val accentColor = if (isTerm) colors.warning else colors.directAdded
                    val rowShape = RoundedCornerShape(OrbitSpacing.md)
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = OrbitChromeTokens.MenuMinRowHeight)
                            .clip(rowShape)
                            .background(if (isIncluded) colors.subtleFill else Color.Transparent, rowShape)
                            .border(OrbitSpacing.hairline, colors.hairline, rowShape)
                            .toggleable(
                                value = isIncluded,
                                role = Role.Checkbox,
                                onValueChange = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    keyboardController?.hide()
                                    onToggle()
                                    onDismiss()
                                },
                            )
                            .semantics(mergeDescendants = true) {}
                            .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (isTerm) OrbitLucideIcons.SquareTerminal else OrbitLucideIcons.FileDiff,
                            contentDescription = null,
                            tint = accentColor,
                            size = OrbitSpacing.iconMd,
                        )
                        Column(
                            modifier = Modifier.weight(1f),
                            verticalArrangement = Arrangement.spacedBy(2.dp),
                        ) {
                            Text(
                                text = opt.tag,
                                style = typography.codeMedium,
                                color = colors.fgPrimary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            Text(
                                text = opt.subtitle,
                                style = typography.meta,
                                color = colors.fgSecondary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        if (isIncluded) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Check,
                                contentDescription = null,
                                tint = accentColor,
                                size = OrbitSpacing.iconMd,
                            )
                        }
                    }
                }

                // Slash workflows (header hidden when filtered list is empty; strictly non-clickable)
                if (filteredWorkflows.isNotEmpty()) {
                    item(key = "slash_header", contentType = "section_header") {
                        Column(modifier = Modifier.fillMaxWidth()) {
                            if (filteredQuickOptions.isNotEmpty()) {
                                Spacer(modifier = Modifier.height(OrbitSpacing.xs))
                            }
                            Text(
                                text = stringResource(R.string.auto_tab_workflows),
                                style = typography.metaSemiBold,
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier
                                    .padding(vertical = OrbitSpacing.xs)
                                    .semantics { heading() },
                            )
                        }
                    }

                    items(
                        items = filteredWorkflows,
                        key = { "wf:${it.command}" },
                        contentType = { "workflow" },
                    ) { wf ->
                        val isSelected = activeSlashCommand == wf.command
                        val rowShape = RoundedCornerShape(OrbitSpacing.md)
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = OrbitChromeTokens.MenuMinRowHeight)
                                .clip(rowShape)
                                .background(if (isSelected) colors.subtleFill else Color.Transparent, rowShape)
                                .selectable(
                                    selected = isSelected,
                                    role = Role.RadioButton,
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        keyboardController?.hide()
                                        onSelectSlash(wf.command)
                                        onDismiss()
                                    },
                                )
                                .semantics(mergeDescendants = true) {}
                                .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Terminal,
                                contentDescription = null,
                                tint = colors.primary,
                                size = OrbitSpacing.iconMd,
                            )
                            Column(
                                modifier = Modifier.weight(1f),
                                verticalArrangement = Arrangement.spacedBy(2.dp),
                            ) {
                                Text(
                                    text = wf.command,
                                    style = typography.codeMedium,
                                    color = colors.primary,
                                    maxLines = 1,
                                    softWrap = false,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                Text(
                                    text = wf.description,
                                    style = typography.meta,
                                    color = colors.fgSecondary,
                                    maxLines = 1,
                                    softWrap = false,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            if (isSelected) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.Check,
                                    contentDescription = null,
                                    tint = colors.primary,
                                    size = OrbitSpacing.iconSm,
                                )
                            }
                        }
                    }
                }

                // Workspace @files
                if (showFilesSection) {
                    item(key = "files_header", contentType = "section_header") {
                        Column(modifier = Modifier.fillMaxWidth()) {
                            if (filteredQuickOptions.isNotEmpty() || filteredWorkflows.isNotEmpty()) {
                                HorizontalDivider(
                                    thickness = OrbitSpacing.hairline,
                                    color = colors.hairline,
                                    modifier = Modifier.padding(vertical = OrbitSpacing.xs),
                                )
                            }
                            Text(
                                text = "${stringResource(R.string.files_title)} (${uniqueFiles.size})",
                                style = typography.metaSemiBold.copy(fontFeatureSettings = "tnum"),
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier
                                    .padding(vertical = OrbitSpacing.xs)
                                    .semantics { heading() },
                            )
                        }
                    }

                    if (filteredFiles.isEmpty()) {
                        item(key = "empty_files", contentType = "empty") {
                            Text(
                                text = stringResource(
                                    if (uniqueFiles.isEmpty() && trimmedQuery.isEmpty()) {
                                        R.string.files_empty
                                    } else {
                                        R.string.composer_mentions_empty
                                    },
                                ),
                                style = typography.subhead,
                                color = colors.fgMuted,
                                modifier = Modifier.padding(vertical = OrbitSpacing.sm),
                            )
                        }
                    } else {
                        items(
                            items = filteredFiles,
                            key = { "file:$it" },
                            contentType = { "file" },
                        ) { path ->
                            val added = path in mentionedSet
                            val rowShape = RoundedCornerShape(OrbitSpacing.sm)
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitChromeTokens.MenuMinRowHeight)
                                    .clip(rowShape)
                                    .background(if (added) colors.subtleFill else Color.Transparent, rowShape)
                                    .toggleable(
                                        value = added,
                                        role = Role.Checkbox,
                                        onValueChange = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            keyboardController?.hide()
                                            onAddFileMention(path)
                                            onDismiss()
                                        },
                                    )
                                    .semantics(mergeDescendants = true) {}
                                    .padding(
                                        horizontal = OrbitSpacing.sm,
                                        vertical = OrbitChromeTokens.MenuRowVerticalPadding,
                                    ),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = orbitSemanticFileLucideIcon(path.substringAfterLast('/')),
                                    contentDescription = null,
                                    tint = if (added) colors.primary else colors.fgMuted,
                                    size = OrbitSpacing.iconSm,
                                )
                                Text(
                                    text = path,
                                    style = typography.code,
                                    color = if (added) colors.primary else colors.fgPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.MiddleEllipsis,
                                    modifier = Modifier.weight(1f),
                                )
                                if (added) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Check,
                                        contentDescription = null,
                                        tint = colors.primary,
                                        size = OrbitSpacing.iconSm,
                                    )
                                }
                            }
                        }
                    }
                }
            }

            Spacer(modifier = Modifier.height(OrbitSpacing.xs))
        }
    }
}
