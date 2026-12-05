package dev.orbit.android.ui.sheets

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.ui.shell.formatCompactHostCardLabel
import dev.orbit.android.ui.shell.formatCompactHostLabel
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitGroupedSectionHeader
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import uniffi.orbit_ffi_uniffi.FfiClientProject
import uniffi.orbit_ffi_uniffi.FfiDirectoryListing
import uniffi.orbit_ffi_uniffi.FfiDiscoveredProject
import uniffi.orbit_ffi_uniffi.FfiHostCard

private data class WorkspaceBreadcrumb(
    val id: String,
    val label: String,
    val targetPath: String,
)

private fun buildBreadcrumbs(rawPath: String): List<WorkspaceBreadcrumb> {
    val trimmed = rawPath.trim()
    if (trimmed.isEmpty() || trimmed == "~") {
        return listOf(WorkspaceBreadcrumb("~", "~", "~"))
    }
    if (trimmed == "/") {
        return listOf(WorkspaceBreadcrumb("/", "/", "/"))
    }
    val isAbsolute = trimmed.startsWith("/")
    val parts = trimmed.split('/').filter { it.isNotEmpty() }
    val out = mutableListOf<WorkspaceBreadcrumb>()
    if (isAbsolute) {
        if (parts.size >= 2 && (parts[0] == "Users" || parts[0] == "home")) {
            val homePath = "/${parts[0]}/${parts[1]}"
            out += WorkspaceBreadcrumb(homePath, "~", homePath)
            var running = homePath
            parts.drop(2).forEach { part ->
                running = "$running/$part"
                out += WorkspaceBreadcrumb(running, part, running)
            }
        } else {
            out += WorkspaceBreadcrumb("/", "/", "/")
            var running = ""
            parts.forEach { part ->
                running = "$running/$part"
                out += WorkspaceBreadcrumb(running, part, running)
            }
        }
    } else {
        var running = ""
        parts.forEachIndexed { index, part ->
            running = if (index == 0) part else "$running/$part"
            out += WorkspaceBreadcrumb(running, part, running)
        }
    }
    return out
}

/**
 * Workspace Directory Browser (`H-34`, `H-35`, `H-40`, `H-59`).
 * - Single-detent LARGE sheet (`skipPartiallyExpanded = true`) on `colors.groupedCanvas`.
 * - Minimalist inline `~ / Code / orbit` breadcrumb trail (NO conflicting top-left back button,
 *   NO pill breadcrumbs, plain non-tappable current directory, single `/` separators).
 * - Hides dot-directories by default (with quick toggle when present).
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DirectoryBrowserSheet(
    initialPath: String,
    hostDisplayName: String?,
    isMultiHost: Boolean,
    listing: FfiDirectoryListing?,
    pinnedProjects: List<FfiClientProject>,
    discoveredProjects: List<FfiDiscoveredProject>,
    onBrowsePath: (String?) -> Unit,
    onSelectDirectory: (String) -> Unit,
    onPinProject: (name: String, directory: String) -> Unit,
    onUnpinProject: (projectId: String) -> Unit,
    onDismiss: () -> Unit,
    host: FfiHostCard? = null,
    allHosts: List<FfiHostCard> = emptyList(),
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val keyboardController = LocalSoftwareKeyboardController.current
    val pathFocusRequester = remember { FocusRequester() }
    val pathInteraction = remember { MutableInteractionSource() }
    val filterFocusRequester = remember { FocusRequester() }
    val filterInteraction = remember { MutableInteractionSource() }
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    val resolvedHostLabel = remember(host, allHosts, hostDisplayName) {
        when {
            host != null -> formatCompactHostCardLabel(host, allHosts)
            !hostDisplayName.isNullOrBlank() -> formatCompactHostLabel(hostDisplayName)
            else -> null
        }
    }

    val currentPath = (listing?.currentPath ?: initialPath).ifBlank { "~" }
    val currentFolderName = remember(currentPath) {
        OrbitFormatters.shortPath(currentPath).ifBlank { currentPath }
    }
    val currentCompactPath = remember(currentPath) { OrbitFormatters.compactPath(currentPath) }

    var isEditingPath by remember { mutableStateOf(false) }
    var manualPathInput by remember(currentPath) { mutableStateOf(currentPath) }
    var filterQuery by remember { mutableStateOf("") }
    var showHiddenDirs by rememberSaveable { mutableStateOf(false) }

    val normalizedFilter = remember(filterQuery) { filterQuery.trim().lowercase() }
    val breadcrumbs = remember(currentPath) { buildBreadcrumbs(currentPath) }
    val breadcrumbScroll = rememberScrollState()

    val hiddenDotDirCount = remember(listing) {
        listing?.entries.orEmpty().count { it.name.startsWith(".") }
    }

    val filteredEntries = remember(listing, normalizedFilter, showHiddenDirs) {
        val all = listing?.entries.orEmpty().distinctBy { it.path }
        val includeHidden = showHiddenDirs || normalizedFilter.startsWith(".")
        all.filter { entry ->
            val hiddenAllowed = includeHidden || !entry.name.startsWith(".")
            val queryMatch = normalizedFilter.isEmpty() ||
                entry.name.lowercase().contains(normalizedFilter)
            hiddenAllowed && queryMatch
        }
    }

    val filteredRepos = remember(discoveredProjects, normalizedFilter) {
        val base = discoveredProjects
            .filter { !it.path.contains("/worktrees/") }
            .distinctBy { it.path }
        if (normalizedFilter.isEmpty()) base
        else base.filter {
            it.name.lowercase().contains(normalizedFilter) ||
                it.path.lowercase().contains(normalizedFilter) ||
                (it.gitBranch?.lowercase()?.contains(normalizedFilter) == true)
        }
    }

    val pinnedMatch = remember(pinnedProjects, currentPath) {
        pinnedProjects.firstOrNull { proj ->
            proj.directories.any { OrbitFormatters.pathsEquivalent(it, currentPath) }
        }
    }

    LaunchedEffect(initialPath) {
        onBrowsePath(initialPath.takeIf { it.isNotBlank() && it != "~" })
    }

    LaunchedEffect(currentPath) {
        breadcrumbScroll.animateScrollTo(breadcrumbScroll.maxValue)
    }

    fun submitManualPath() {
        val trimmed = manualPathInput.trim()
        keyboardController?.hide()
        haptics.perform(OrbitHapticTier.SELECTION)
        filterQuery = ""
        onBrowsePath(trimmed.ifEmpty { null })
        isEditingPath = false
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
                .fillMaxHeight(0.92f)
                .imePadding()
                .navigationBarsPadding(),
        ) {
            // Clean Single-Bar Header: Title (+ optional multi-host subtitle) + Close
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = OrbitSpacing.lg)
                    .padding(bottom = OrbitSpacing.sm),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = stringResource(R.string.w2_tools_dir_title),
                        style = typography.title,
                        color = colors.fgPrimary,
                        maxLines = 1,
                    )
                    if (isMultiHost && !resolvedHostLabel.isNullOrBlank()) {
                        Text(
                            text = resolvedHostLabel,
                            style = typography.meta,
                            color = colors.fgMuted,
                            maxLines = 1,
                            overflow = TextOverflow.MiddleEllipsis,
                        )
                    }
                }
                OrbitSheetCloseButton(onClick = onDismiss)
            }

            // Minimalist Inline Breadcrumb Trail (NO top-left back button!) or Manual Path Input + Filter
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = OrbitSpacing.lg)
                    .padding(bottom = OrbitSpacing.md),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                if (isEditingPath) {
                    val fieldShape = RoundedCornerShape(10.dp)
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = OrbitSpacing.touchTarget)
                            .clip(fieldShape)
                            .background(colors.elevated, fieldShape)
                            .border(OrbitSpacing.hairline, colors.hairline, fieldShape)
                            .clickable(
                                interactionSource = pathInteraction,
                                indication = null,
                            ) {
                                pathFocusRequester.requestFocus()
                            }
                            .padding(start = OrbitSpacing.md, end = OrbitSpacing.xs, top = 4.dp, bottom = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Folder,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 15.dp,
                        )
                        Box(
                            modifier = Modifier
                                .weight(1f)
                                .padding(horizontal = OrbitSpacing.xs, vertical = 6.dp),
                            contentAlignment = Alignment.CenterStart,
                        ) {
                            if (manualPathInput.isEmpty()) {
                                Text(
                                    text = stringResource(R.string.w2_tools_dir_path_placeholder),
                                    style = typography.code,
                                    color = colors.fgMuted,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            BasicTextField(
                                value = manualPathInput,
                                onValueChange = { manualPathInput = it },
                                singleLine = true,
                                textStyle = typography.code.copy(color = colors.fgPrimary),
                                cursorBrush = SolidColor(colors.primary),
                                keyboardOptions = KeyboardOptions(
                                    autoCorrectEnabled = false,
                                    imeAction = ImeAction.Go,
                                ),
                                keyboardActions = KeyboardActions(onGo = { submitManualPath() }),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .focusRequester(pathFocusRequester),
                            )
                        }
                        Button(
                            onClick = { submitManualPath() },
                            shape = CircleShape,
                            colors = ButtonDefaults.buttonColors(
                                containerColor = colors.primary,
                                contentColor = colors.onPrimary,
                            ),
                            contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                            modifier = Modifier.heightIn(min = 36.dp),
                        ) {
                            Text(
                                text = stringResource(R.string.w2_tools_dir_go),
                                style = typography.metaSemiBold,
                                color = colors.onPrimary,
                                maxLines = 1,
                            )
                        }
                        IconButton(
                            onClick = {
                                keyboardController?.hide()
                                isEditingPath = false
                                manualPathInput = currentPath
                            },
                            modifier = Modifier.size(40.dp),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.X,
                                contentDescription = stringResource(R.string.w2_tools_dir_cancel_path_a11y),
                                tint = colors.fgMuted,
                                size = 14.dp,
                            )
                        }
                    }
                } else {
                    val groupedCanvas = colors.groupedCanvas
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = OrbitSpacing.touchTarget),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    ) {
                        Box(
                            modifier = Modifier
                                .weight(1f)
                                .drawWithContent {
                                    drawContent()
                                    val fadeWidth = 18.dp.toPx().coerceAtMost(size.width)
                                    if (fadeWidth > 0f) {
                                        drawRect(
                                            brush = Brush.horizontalGradient(
                                                colors = listOf(Color.Transparent, groupedCanvas),
                                                startX = size.width - fadeWidth,
                                                endX = size.width,
                                            ),
                                            topLeft = Offset(size.width - fadeWidth, 0f),
                                            size = Size(fadeWidth, size.height),
                                        )
                                    }
                                },
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .horizontalScroll(breadcrumbScroll)
                                    .padding(end = OrbitSpacing.lg),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(2.dp),
                            ) {
                                breadcrumbs.forEachIndexed { idx, seg ->
                                    val isLast = idx == breadcrumbs.lastIndex
                                    if (idx > 0 && breadcrumbs[idx - 1].label != "/") {
                                        Text(
                                            text = "/",
                                            style = typography.meta,
                                            color = colors.fgMuted.copy(alpha = 0.6f),
                                            modifier = Modifier
                                                .clearAndSetSemantics {}
                                                .padding(horizontal = 2.dp),
                                        )
                                    }
                                    if (isLast) {
                                        // Final current directory rendered as plain non-tappable text
                                        Text(
                                            text = seg.label,
                                            style = typography.metaSemiBold,
                                            color = colors.fgPrimary,
                                            maxLines = 1,
                                            modifier = Modifier.padding(horizontal = 4.dp, vertical = 8.dp),
                                        )
                                    } else {
                                        Box(
                                            modifier = Modifier
                                                .heightIn(min = OrbitSpacing.touchTarget)
                                                .clip(RoundedCornerShape(6.dp))
                                                .clickable(role = Role.Button) {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    filterQuery = ""
                                                    onBrowsePath(seg.targetPath)
                                                }
                                                .padding(horizontal = 6.dp, vertical = 8.dp),
                                            contentAlignment = Alignment.Center,
                                        ) {
                                            Text(
                                                text = seg.label,
                                                style = typography.metaMedium,
                                                color = colors.fgSecondary,
                                                maxLines = 1,
                                            )
                                        }
                                    }
                                }
                            }
                        }

                        IconButton(
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                manualPathInput = currentPath
                                isEditingPath = true
                            },
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Pencil,
                                contentDescription = stringResource(R.string.w2_tools_dir_edit_path_a11y),
                                tint = colors.fgSecondary,
                                size = 15.dp,
                            )
                        }
                    }
                }

                // Quiet Single-Line Filter Input + Optional Dot-Directories Toggle
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    val filterShape = RoundedCornerShape(10.dp)
                    Row(
                        modifier = Modifier
                            .weight(1f)
                            .heightIn(min = OrbitSpacing.touchTarget)
                            .clip(filterShape)
                            .background(colors.elevated, filterShape)
                            .border(OrbitSpacing.hairline, colors.hairline, filterShape)
                            .clickable(
                                interactionSource = filterInteraction,
                                indication = null,
                            ) {
                                filterFocusRequester.requestFocus()
                            }
                            .padding(start = OrbitSpacing.md, end = OrbitSpacing.xs),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Search,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 15.dp,
                        )
                        Box(
                            modifier = Modifier
                                .weight(1f)
                                .padding(vertical = 8.dp),
                            contentAlignment = Alignment.CenterStart,
                        ) {
                            if (filterQuery.isEmpty()) {
                                Text(
                                    text = stringResource(R.string.w2_tools_dir_filter_placeholder),
                                    style = typography.subhead,
                                    color = colors.fgMuted,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            BasicTextField(
                                value = filterQuery,
                                onValueChange = { filterQuery = it },
                                singleLine = true,
                                textStyle = typography.subhead.copy(color = colors.fgPrimary),
                                cursorBrush = SolidColor(colors.primary),
                                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                                keyboardActions = KeyboardActions(
                                    onSearch = { keyboardController?.hide() },
                                ),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .focusRequester(filterFocusRequester),
                            )
                        }
                        if (filterQuery.isNotEmpty()) {
                            IconButton(
                                onClick = { filterQuery = "" },
                                modifier = Modifier.size(40.dp),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.X,
                                    contentDescription = stringResource(R.string.w2_tools_files_clear_search_a11y),
                                    tint = colors.fgMuted,
                                    size = 13.dp,
                                )
                            }
                        } else {
                            Spacer(modifier = Modifier.size(OrbitSpacing.sm))
                        }
                    }

                    if (hiddenDotDirCount > 0) {
                        Box(
                            modifier = Modifier
                                .heightIn(min = OrbitSpacing.touchTarget)
                                .clip(CircleShape)
                                .background(
                                    if (showHiddenDirs) colors.primary else colors.elevated,
                                    CircleShape,
                                )
                                .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                                .toggleable(
                                    value = showHiddenDirs,
                                    role = Role.Switch,
                                    onValueChange = { next ->
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        showHiddenDirs = next
                                    },
                                )
                                .padding(horizontal = OrbitSpacing.md, vertical = 8.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = if (showHiddenDirs) {
                                    stringResource(R.string.w2_tools_files_hide_hidden)
                                } else {
                                    stringResource(R.string.w2_tools_files_show_hidden, hiddenDotDirCount)
                                },
                                style = typography.metaMedium,
                                color = if (showHiddenDirs) colors.onPrimary else colors.fgSecondary,
                                maxLines = 1,
                            )
                        }
                    }
                }
            }

            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            // Virtualized Grouped Lists (Folders + Discovered Repositories) with Sheet-Safe Nested Scroll
            LazyColumn(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth(),
                contentPadding = PaddingValues(OrbitSpacing.lg),
                verticalArrangement = Arrangement.Top,
            ) {
                // Section 1: Folders
                item(key = "folders_header", contentType = "section_header") {
                    OrbitGroupedSectionHeader(
                        title = stringResource(R.string.w2_tools_dir_folders_section),
                        modifier = Modifier.padding(bottom = OrbitSpacing.xs + 2.dp),
                    )
                }

                if (listing == null) {
                    item(key = "folders_loading", contentType = "status_card") {
                        OrbitGroupedInsetCard {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(16.dp),
                                    strokeWidth = 2.dp,
                                    color = colors.fgSecondary,
                                )
                                Text(
                                    text = stringResource(R.string.w2_tools_dir_loading),
                                    style = typography.subhead,
                                    color = colors.fgSecondary,
                                )
                            }
                        }
                    }
                } else if (filteredEntries.isEmpty()) {
                    item(key = "folders_empty", contentType = "status_card") {
                        OrbitGroupedInsetCard {
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                contentAlignment = Alignment.CenterStart,
                            ) {
                                Text(
                                    text = stringResource(
                                        if (normalizedFilter.isEmpty()) {
                                            R.string.w2_tools_dir_no_subfolders
                                        } else {
                                            R.string.w2_tools_dir_no_matching_folders
                                        },
                                    ),
                                    style = typography.subhead,
                                    color = colors.fgMuted,
                                )
                            }
                        }
                    }
                } else {
                    itemsIndexed(
                        items = filteredEntries,
                        key = { _, entry -> "dir:${entry.path}" },
                        contentType = { _, _ -> "folder_row" },
                    ) { idx, entry ->
                        OrbitSegmentedCardSlot(
                            isFirst = idx == 0,
                            isLast = idx == filteredEntries.lastIndex,
                            dividerStartPadding = 42.dp,
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .semantics(mergeDescendants = true) {}
                                    .clickable(role = Role.Button) {
                                        keyboardController?.hide()
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        filterQuery = ""
                                        onBrowsePath(entry.path)
                                    }
                                    .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(10.dp),
                            ) {
                                Box(
                                    modifier = Modifier.size(20.dp),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = if (entry.isGitRepo) {
                                            OrbitLucideIcons.FolderGit2
                                        } else {
                                            OrbitLucideIcons.Folder
                                        },
                                        contentDescription = null,
                                        tint = if (entry.isGitRepo) colors.primary else colors.fgSecondary,
                                        size = 16.dp,
                                    )
                                }
                                Row(
                                    modifier = Modifier.weight(1f),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                ) {
                                    Text(
                                        text = entry.name,
                                        style = typography.subheadMedium,
                                        color = colors.fgPrimary,
                                        maxLines = 1,
                                        overflow = TextOverflow.MiddleEllipsis,
                                        modifier = Modifier.weight(1f, fill = false),
                                    )
                                    if (entry.isGitRepo) {
                                        Box(
                                            modifier = Modifier
                                                .clip(CircleShape)
                                                .background(colors.subtleFill, CircleShape)
                                                .padding(horizontal = 6.dp, vertical = 1.dp),
                                        ) {
                                            Text(
                                                text = stringResource(R.string.w2_tools_dir_git_badge),
                                                style = typography.meta,
                                                color = colors.fgSecondary,
                                                maxLines = 1,
                                            )
                                        }
                                    }
                                }
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.ChevronRight,
                                    contentDescription = null,
                                    tint = colors.fgMuted,
                                    size = 14.dp,
                                )
                            }
                        }
                    }
                }

                // Section 2: Discovered Repositories (1-Tap Direct Open)
                if (filteredRepos.isNotEmpty()) {
                    item(key = "repos_spacer", contentType = "section_spacer") {
                        Spacer(modifier = Modifier.height(OrbitSpacing.xl))
                    }
                    item(key = "repos_header", contentType = "section_header") {
                        OrbitGroupedSectionHeader(
                            title = stringResource(R.string.w2_tools_dir_repos_section),
                            modifier = Modifier.padding(bottom = OrbitSpacing.xs + 2.dp),
                        )
                    }
                    itemsIndexed(
                        items = filteredRepos,
                        key = { _, repo -> "repo:${repo.path}" },
                        contentType = { _, _ -> "repo_row" },
                    ) { idx, repo ->
                        val isCurrent = remember(repo.path, currentPath) {
                            OrbitFormatters.pathsEquivalent(repo.path, currentPath)
                        }
                        val compactRepoPath = remember(repo.path) {
                            OrbitFormatters.compactPath(repo.path)
                        }
                        OrbitSegmentedCardSlot(
                            isFirst = idx == 0,
                            isLast = idx == filteredRepos.lastIndex,
                            dividerStartPadding = 42.dp,
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = 52.dp)
                                    .semantics(mergeDescendants = true) {}
                                    .clickable(role = Role.Button) {
                                        keyboardController?.hide()
                                        haptics.perform(OrbitHapticTier.ACTION)
                                        onSelectDirectory(repo.path)
                                        onDismiss()
                                    }
                                    .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(10.dp),
                            ) {
                                Box(
                                    modifier = Modifier.size(20.dp),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.FolderGit2,
                                        contentDescription = null,
                                        tint = colors.primary,
                                        size = 16.dp,
                                    )
                                }
                                Column(
                                    modifier = Modifier.weight(1f),
                                    verticalArrangement = Arrangement.spacedBy(1.dp),
                                ) {
                                    Text(
                                        text = repo.name,
                                        style = if (isCurrent) typography.subheadSemiBold else typography.subheadMedium,
                                        color = colors.fgPrimary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                    Text(
                                        text = compactRepoPath,
                                        style = typography.code,
                                        color = colors.fgMuted,
                                        maxLines = 1,
                                        overflow = TextOverflow.MiddleEllipsis,
                                    )
                                }
                                repo.gitBranch?.takeIf { it.isNotBlank() }?.let { branch ->
                                    Text(
                                        text = branch,
                                        style = typography.meta,
                                        color = colors.fgSecondary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.widthIn(max = 104.dp),
                                    )
                                }
                            }
                        }
                    }
                }
            }

            // Sticky Bottom Thumb-Zone Action Dock
            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(colors.groupedCanvas)
                    .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.md),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Folder,
                        contentDescription = null,
                        tint = colors.fgMuted,
                        size = 13.dp,
                    )
                    Text(
                        text = currentCompactPath,
                        style = typography.code,
                        color = colors.fgSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.MiddleEllipsis,
                    )
                }

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    val isPinned = pinnedMatch != null
                    val btnShape = CircleShape

                    Row(
                        modifier = Modifier
                            .heightIn(min = OrbitSpacing.touchTarget)
                            .clip(btnShape)
                            .background(colors.elevated, btnShape)
                            .border(OrbitSpacing.hairline, colors.hairline, btnShape)
                            .semantics(mergeDescendants = true) {}
                            .clickable(role = Role.Button) {
                                haptics.perform(OrbitHapticTier.ACTION)
                                if (pinnedMatch != null) {
                                    onUnpinProject(pinnedMatch.projectId)
                                } else {
                                    onPinProject(currentFolderName, currentPath)
                                }
                            }
                            .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (isPinned) OrbitLucideIcons.PinOff else OrbitLucideIcons.Pin,
                            contentDescription = null,
                            tint = if (isPinned) colors.primary else colors.fgPrimary,
                            size = 15.dp,
                        )
                        Text(
                            text = stringResource(
                                if (isPinned) R.string.w2_tools_dir_pinned else R.string.w2_tools_dir_pin,
                            ),
                            style = typography.subheadMedium,
                            color = if (isPinned) colors.primary else colors.fgPrimary,
                            maxLines = 1,
                        )
                    }

                    Box(
                        modifier = Modifier
                            .weight(1f)
                            .heightIn(min = OrbitSpacing.touchTarget)
                            .clip(btnShape)
                            .background(colors.primary, btnShape)
                            .clickable(role = Role.Button) {
                                haptics.perform(OrbitHapticTier.ACTION)
                                onSelectDirectory(currentPath)
                                onDismiss()
                            }
                            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = stringResource(R.string.w2_tools_dir_open_folder, currentFolderName),
                            style = typography.subheadSemiBold,
                            color = colors.onPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.MiddleEllipsis,
                        )
                    }
                }
            }
        }
    }
}
