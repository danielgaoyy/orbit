package dev.orbit.android.ui.shell

import androidx.compose.runtime.Immutable

enum class OrbitHeaderMode {
    UNPAIRED,
    OVERVIEW,
    PA_SETUP,
    DRAFT,
    SUBAGENT,
    PERSONAL_AGENT,
    ACTIVE_SESSION,
}

enum class OrbitHeaderTitleKind {
    ORBIT,
    OVERVIEW,
    PERSONAL_AGENT,
    NEW_CONVERSATION,
    TEXT,
}

enum class OrbitHeaderSubtitleKind {
    NONE,
    HOSTS_COUNT,
    NETWORK_OFFLINE,
    CONNECTING,
    OFFLINE,
    SUBAGENT_PARENT,
    WORKTREE_BRANCH,
    HOST_WORKTREE,
    HOST_REPO,
    REPO_BRANCH,
    REPO,
    HOST_SELECT_PROJECT,
    SELECT_PROJECT,
}

enum class OrbitHeaderDegradedTone {
    NONE,
    WARNING,
    CONNECTING,
    DANGER,
}

enum class OrbitHeaderTitleAction {
    NONE,
    PAIR_HOST,
    RECONNECT,
    WORKSPACE_MENU,
}

@Immutable
data class OrbitHeaderDisplayInput(
    val hasPairedHosts: Boolean,
    val isShowingGlobalOverview: Boolean = false,
    val isShowingPaSetup: Boolean = false,
    val isPersonalAgentSession: Boolean = false,
    val isDraft: Boolean = false,
    val isNetworkOffline: Boolean = false,
    val agentTitle: String = "",
    val parentAgentTitle: String? = null,
    val activeCwd: String = "",
    val hostName: String = "",
    val hostCount: Int = 0,
    val isConnectionHealthy: Boolean = true,
    val isConnecting: Boolean = false,
    val gitBranch: String = "",
    val isWorktree: Boolean = false,
)

@Immutable
data class OrbitHeaderDisplayModel(
    val mode: OrbitHeaderMode,
    val titleKind: OrbitHeaderTitleKind,
    val titleText: String,
    val subtitleKind: OrbitHeaderSubtitleKind,
    val subtitlePrimary: String,
    val subtitleSecondary: String,
    val degradedTone: OrbitHeaderDegradedTone,
    val showsLeadingBack: Boolean,
    val showsTitleChevron: Boolean,
    val titleAction: OrbitHeaderTitleAction,
    val allowsScrollDivider: Boolean,
    val showsOverviewButton: Boolean,
    val isCwdUnset: Boolean,
)

fun isOrbitWorkspaceCwdUnset(activeCwd: String): Boolean {
    val clean = activeCwd.trim()
    return clean.isEmpty() || clean == "~"
}

fun orbitHeaderBasenameOfCwd(activeCwd: String): String {
    val trimmed = activeCwd.trim()
    if (trimmed.isEmpty() || trimmed == "~") return ""
    val normalized = trimmed.replace('\\', '/').trimEnd('/')
    if (normalized.isEmpty()) return "/"
    val idx = normalized.lastIndexOf('/')
    return if (idx >= 0) normalized.substring(idx + 1).ifEmpty { normalized } else normalized
}

/**
 * Pure unified Mobile Header v2 state machine mirrored 1:1 with iOS `OrbitHeaderDisplayLogic`
 * and HarmonyOS `TopBarDisplayModel.ets`:
 * - Silent when healthy (zero green/blue online dot clutter).
 * - Never leaks `'~'` in title or subtitle.
 * - Normalizes Personal Agent titles and keeps Draft header middle blank.
 */
fun resolveOrbitHeaderDisplayModel(input: OrbitHeaderDisplayInput): OrbitHeaderDisplayModel {
    val hostName = input.hostName.trim()
    val cwdUnset = isOrbitWorkspaceCwdUnset(input.activeCwd)
    val repo = orbitHeaderBasenameOfCwd(input.activeCwd)
    val branch = input.gitBranch.trim()
    val cleanTitle = input.agentTitle.trim()

    if (!input.hasPairedHosts) {
        return OrbitHeaderDisplayModel(
            mode = OrbitHeaderMode.UNPAIRED,
            titleKind = OrbitHeaderTitleKind.ORBIT,
            titleText = "Orbit",
            subtitleKind = OrbitHeaderSubtitleKind.NONE,
            subtitlePrimary = "",
            subtitleSecondary = "",
            degradedTone = OrbitHeaderDegradedTone.NONE,
            showsLeadingBack = false,
            showsTitleChevron = false,
            titleAction = OrbitHeaderTitleAction.PAIR_HOST,
            allowsScrollDivider = false,
            showsOverviewButton = false,
            isCwdUnset = cwdUnset,
        )
    }

    if (input.isShowingGlobalOverview) {
        return OrbitHeaderDisplayModel(
            mode = OrbitHeaderMode.OVERVIEW,
            titleKind = OrbitHeaderTitleKind.OVERVIEW,
            titleText = "",
            subtitleKind = OrbitHeaderSubtitleKind.NONE,
            subtitlePrimary = "",
            subtitleSecondary = "",
            degradedTone = OrbitHeaderDegradedTone.NONE,
            showsLeadingBack = false,
            showsTitleChevron = false,
            titleAction = OrbitHeaderTitleAction.NONE,
            allowsScrollDivider = true,
            showsOverviewButton = false,
            isCwdUnset = cwdUnset,
        )
    }

    if (input.isShowingPaSetup) {
        return OrbitHeaderDisplayModel(
            mode = OrbitHeaderMode.PA_SETUP,
            titleKind = OrbitHeaderTitleKind.PERSONAL_AGENT,
            titleText = "",
            subtitleKind = if (input.hostCount > 1) OrbitHeaderSubtitleKind.HOSTS_COUNT else OrbitHeaderSubtitleKind.NONE,
            subtitlePrimary = hostName,
            subtitleSecondary = "",
            degradedTone = OrbitHeaderDegradedTone.NONE,
            showsLeadingBack = false,
            showsTitleChevron = false,
            titleAction = OrbitHeaderTitleAction.NONE,
            allowsScrollDivider = false,
            showsOverviewButton = false,
            isCwdUnset = cwdUnset,
        )
    }

    if (input.isDraft) {
        return OrbitHeaderDisplayModel(
            mode = OrbitHeaderMode.DRAFT,
            titleKind = OrbitHeaderTitleKind.NEW_CONVERSATION,
            titleText = "",
            subtitleKind = OrbitHeaderSubtitleKind.NONE,
            subtitlePrimary = "",
            subtitleSecondary = "",
            degradedTone = OrbitHeaderDegradedTone.NONE,
            showsLeadingBack = false,
            showsTitleChevron = false,
            titleAction = OrbitHeaderTitleAction.NONE,
            allowsScrollDivider = false,
            showsOverviewButton = false,
            isCwdUnset = cwdUnset,
        )
    }

    if (input.parentAgentTitle != null) {
        val cleanParent = input.parentAgentTitle.trim()
        val titleKind = if (cleanTitle.isEmpty()) OrbitHeaderTitleKind.NEW_CONVERSATION else OrbitHeaderTitleKind.TEXT
        if (input.isNetworkOffline) {
            return OrbitHeaderDisplayModel(
                mode = OrbitHeaderMode.SUBAGENT,
                titleKind = titleKind,
                titleText = cleanTitle,
                subtitleKind = OrbitHeaderSubtitleKind.NETWORK_OFFLINE,
                subtitlePrimary = "",
                subtitleSecondary = "",
                degradedTone = OrbitHeaderDegradedTone.WARNING,
                showsLeadingBack = true,
                showsTitleChevron = false,
                titleAction = OrbitHeaderTitleAction.NONE,
                allowsScrollDivider = true,
                showsOverviewButton = false,
                isCwdUnset = cwdUnset,
            )
        }
        if (!input.isConnectionHealthy) {
            return OrbitHeaderDisplayModel(
                mode = OrbitHeaderMode.SUBAGENT,
                titleKind = titleKind,
                titleText = cleanTitle,
                subtitleKind = if (input.isConnecting) OrbitHeaderSubtitleKind.CONNECTING else OrbitHeaderSubtitleKind.OFFLINE,
                subtitlePrimary = hostName,
                subtitleSecondary = "",
                degradedTone = if (input.isConnecting) OrbitHeaderDegradedTone.CONNECTING else OrbitHeaderDegradedTone.DANGER,
                showsLeadingBack = true,
                showsTitleChevron = false,
                titleAction = if (input.isConnecting) OrbitHeaderTitleAction.NONE else OrbitHeaderTitleAction.RECONNECT,
                allowsScrollDivider = true,
                showsOverviewButton = false,
                isCwdUnset = cwdUnset,
            )
        }
        return OrbitHeaderDisplayModel(
            mode = OrbitHeaderMode.SUBAGENT,
            titleKind = titleKind,
            titleText = cleanTitle,
            subtitleKind = OrbitHeaderSubtitleKind.SUBAGENT_PARENT,
            subtitlePrimary = cleanParent,
            subtitleSecondary = "",
            degradedTone = OrbitHeaderDegradedTone.NONE,
            showsLeadingBack = true,
            showsTitleChevron = false,
            titleAction = OrbitHeaderTitleAction.NONE,
            allowsScrollDivider = true,
            showsOverviewButton = false,
            isCwdUnset = cwdUnset,
        )
    }

    if (input.isPersonalAgentSession) {
        if (input.isNetworkOffline) {
            return OrbitHeaderDisplayModel(
                mode = OrbitHeaderMode.PERSONAL_AGENT,
                titleKind = OrbitHeaderTitleKind.PERSONAL_AGENT,
                titleText = "",
                subtitleKind = OrbitHeaderSubtitleKind.NETWORK_OFFLINE,
                subtitlePrimary = "",
                subtitleSecondary = "",
                degradedTone = OrbitHeaderDegradedTone.WARNING,
                showsLeadingBack = false,
                showsTitleChevron = false,
                titleAction = OrbitHeaderTitleAction.NONE,
                allowsScrollDivider = true,
                showsOverviewButton = true,
                isCwdUnset = cwdUnset,
            )
        }
        if (!input.isConnectionHealthy) {
            return OrbitHeaderDisplayModel(
                mode = OrbitHeaderMode.PERSONAL_AGENT,
                titleKind = OrbitHeaderTitleKind.PERSONAL_AGENT,
                titleText = "",
                subtitleKind = if (input.isConnecting) OrbitHeaderSubtitleKind.CONNECTING else OrbitHeaderSubtitleKind.OFFLINE,
                subtitlePrimary = hostName,
                subtitleSecondary = "",
                degradedTone = if (input.isConnecting) OrbitHeaderDegradedTone.CONNECTING else OrbitHeaderDegradedTone.DANGER,
                showsLeadingBack = false,
                showsTitleChevron = false,
                titleAction = if (input.isConnecting) OrbitHeaderTitleAction.NONE else OrbitHeaderTitleAction.RECONNECT,
                allowsScrollDivider = true,
                showsOverviewButton = true,
                isCwdUnset = cwdUnset,
            )
        }
        return OrbitHeaderDisplayModel(
            mode = OrbitHeaderMode.PERSONAL_AGENT,
            titleKind = OrbitHeaderTitleKind.PERSONAL_AGENT,
            titleText = "",
            subtitleKind = if (input.hostCount > 1) OrbitHeaderSubtitleKind.HOSTS_COUNT else OrbitHeaderSubtitleKind.NONE,
            subtitlePrimary = hostName,
            subtitleSecondary = "",
            degradedTone = OrbitHeaderDegradedTone.NONE,
            showsLeadingBack = false,
            showsTitleChevron = false,
            titleAction = OrbitHeaderTitleAction.NONE,
            allowsScrollDivider = true,
            showsOverviewButton = true,
            isCwdUnset = cwdUnset,
        )
    }

    val titleKind = if (cleanTitle.isEmpty()) OrbitHeaderTitleKind.NEW_CONVERSATION else OrbitHeaderTitleKind.TEXT
    if (input.isNetworkOffline) {
        return OrbitHeaderDisplayModel(
            mode = OrbitHeaderMode.ACTIVE_SESSION,
            titleKind = titleKind,
            titleText = cleanTitle,
            subtitleKind = OrbitHeaderSubtitleKind.NETWORK_OFFLINE,
            subtitlePrimary = "",
            subtitleSecondary = "",
            degradedTone = OrbitHeaderDegradedTone.WARNING,
            showsLeadingBack = false,
            showsTitleChevron = false,
            titleAction = OrbitHeaderTitleAction.NONE,
            allowsScrollDivider = true,
            showsOverviewButton = true,
            isCwdUnset = cwdUnset,
        )
    }
    if (!input.isConnectionHealthy) {
        return OrbitHeaderDisplayModel(
            mode = OrbitHeaderMode.ACTIVE_SESSION,
            titleKind = titleKind,
            titleText = cleanTitle,
            subtitleKind = if (input.isConnecting) OrbitHeaderSubtitleKind.CONNECTING else OrbitHeaderSubtitleKind.OFFLINE,
            subtitlePrimary = hostName,
            subtitleSecondary = "",
            degradedTone = if (input.isConnecting) OrbitHeaderDegradedTone.CONNECTING else OrbitHeaderDegradedTone.DANGER,
            showsLeadingBack = false,
            showsTitleChevron = false,
            titleAction = if (input.isConnecting) OrbitHeaderTitleAction.NONE else OrbitHeaderTitleAction.RECONNECT,
            allowsScrollDivider = true,
            showsOverviewButton = true,
            isCwdUnset = cwdUnset,
        )
    }

    val isMultiHost = input.hostCount > 1
    if (cwdUnset) {
        return OrbitHeaderDisplayModel(
            mode = OrbitHeaderMode.ACTIVE_SESSION,
            titleKind = titleKind,
            titleText = cleanTitle,
            subtitleKind = if (hostName.isNotEmpty()) OrbitHeaderSubtitleKind.HOST_SELECT_PROJECT else OrbitHeaderSubtitleKind.SELECT_PROJECT,
            subtitlePrimary = hostName,
            subtitleSecondary = "",
            degradedTone = OrbitHeaderDegradedTone.NONE,
            showsLeadingBack = false,
            showsTitleChevron = true,
            titleAction = OrbitHeaderTitleAction.WORKSPACE_MENU,
            allowsScrollDivider = true,
            showsOverviewButton = true,
            isCwdUnset = true,
        )
    }

    if (input.isWorktree && branch.isNotEmpty()) {
        val multi = isMultiHost && hostName.isNotEmpty()
        return OrbitHeaderDisplayModel(
            mode = OrbitHeaderMode.ACTIVE_SESSION,
            titleKind = titleKind,
            titleText = cleanTitle,
            subtitleKind = if (multi) OrbitHeaderSubtitleKind.HOST_WORKTREE else OrbitHeaderSubtitleKind.WORKTREE_BRANCH,
            subtitlePrimary = if (multi) hostName else branch,
            subtitleSecondary = if (multi) branch else "",
            degradedTone = OrbitHeaderDegradedTone.NONE,
            showsLeadingBack = false,
            showsTitleChevron = true,
            titleAction = OrbitHeaderTitleAction.WORKSPACE_MENU,
            allowsScrollDivider = true,
            showsOverviewButton = true,
            isCwdUnset = false,
        )
    }

    if (isMultiHost && hostName.isNotEmpty()) {
        return OrbitHeaderDisplayModel(
            mode = OrbitHeaderMode.ACTIVE_SESSION,
            titleKind = titleKind,
            titleText = cleanTitle,
            subtitleKind = OrbitHeaderSubtitleKind.HOST_REPO,
            subtitlePrimary = hostName,
            subtitleSecondary = repo,
            degradedTone = OrbitHeaderDegradedTone.NONE,
            showsLeadingBack = false,
            showsTitleChevron = true,
            titleAction = OrbitHeaderTitleAction.WORKSPACE_MENU,
            allowsScrollDivider = true,
            showsOverviewButton = true,
            isCwdUnset = false,
        )
    }

    if (branch.isNotEmpty()) {
        return OrbitHeaderDisplayModel(
            mode = OrbitHeaderMode.ACTIVE_SESSION,
            titleKind = titleKind,
            titleText = cleanTitle,
            subtitleKind = OrbitHeaderSubtitleKind.REPO_BRANCH,
            subtitlePrimary = repo,
            subtitleSecondary = branch,
            degradedTone = OrbitHeaderDegradedTone.NONE,
            showsLeadingBack = false,
            showsTitleChevron = true,
            titleAction = OrbitHeaderTitleAction.WORKSPACE_MENU,
            allowsScrollDivider = true,
            showsOverviewButton = true,
            isCwdUnset = false,
        )
    }

    return OrbitHeaderDisplayModel(
        mode = OrbitHeaderMode.ACTIVE_SESSION,
        titleKind = titleKind,
        titleText = cleanTitle,
        subtitleKind = OrbitHeaderSubtitleKind.REPO,
        subtitlePrimary = repo,
        subtitleSecondary = "",
        degradedTone = OrbitHeaderDegradedTone.NONE,
        showsLeadingBack = false,
        showsTitleChevron = true,
        titleAction = OrbitHeaderTitleAction.WORKSPACE_MENU,
        allowsScrollDivider = true,
        showsOverviewButton = true,
        isCwdUnset = false,
    )
}
