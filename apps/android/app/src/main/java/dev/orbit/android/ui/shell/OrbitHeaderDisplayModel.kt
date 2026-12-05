package dev.orbit.android.ui.shell

import androidx.compose.runtime.Immutable
import java.net.URI
import java.net.URISyntaxException
import java.util.Locale
import kotlin.math.abs
import uniffi.orbit_ffi_uniffi.FfiHostCard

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

@Immutable
data class OrbitHeaderSubtitleParts(
    val isSplit: Boolean,
    val leadingText: String,
    val separator: String,
    val trailingText: String,
    val trailingIsSelectProject: Boolean,
)

/**
 * Splits multi-segment header subtitle kinds (`HOST_WORKTREE`, `HOST_REPO`, `REPO_BRANCH`,
 * `HOST_SELECT_PROJECT`) so the top bar can apply higher shrink priority / `MiddleEllipsis`
 * to the leading host or repo segment while keeping the trailing branch or folder legible.
 */
fun resolveOrbitHeaderSubtitleParts(model: OrbitHeaderDisplayModel): OrbitHeaderSubtitleParts {
    val primary = model.subtitlePrimary.trim()
    val secondary = model.subtitleSecondary.trim()
    return when (model.subtitleKind) {
        OrbitHeaderSubtitleKind.HOST_WORKTREE -> if (primary.isNotEmpty() && secondary.isNotEmpty()) {
            OrbitHeaderSubtitleParts(
                isSplit = true,
                leadingText = primary,
                separator = "·",
                trailingText = secondary,
                trailingIsSelectProject = false,
            )
        } else {
            OrbitHeaderSubtitleParts(
                isSplit = false,
                leadingText = "",
                separator = "",
                trailingText = primary.ifEmpty { secondary },
                trailingIsSelectProject = false,
            )
        }
        OrbitHeaderSubtitleKind.HOST_REPO -> if (primary.isNotEmpty() && secondary.isNotEmpty()) {
            OrbitHeaderSubtitleParts(
                isSplit = true,
                leadingText = primary,
                separator = "/",
                trailingText = secondary,
                trailingIsSelectProject = false,
            )
        } else {
            OrbitHeaderSubtitleParts(
                isSplit = false,
                leadingText = "",
                separator = "",
                trailingText = primary.ifEmpty { secondary },
                trailingIsSelectProject = false,
            )
        }
        OrbitHeaderSubtitleKind.REPO_BRANCH -> if (primary.isNotEmpty() && secondary.isNotEmpty()) {
            OrbitHeaderSubtitleParts(
                isSplit = true,
                leadingText = primary,
                separator = "·",
                trailingText = secondary,
                trailingIsSelectProject = false,
            )
        } else {
            OrbitHeaderSubtitleParts(
                isSplit = false,
                leadingText = "",
                separator = "",
                trailingText = primary.ifEmpty { secondary },
                trailingIsSelectProject = false,
            )
        }
        OrbitHeaderSubtitleKind.HOST_SELECT_PROJECT -> if (primary.isNotEmpty()) {
            OrbitHeaderSubtitleParts(
                isSplit = true,
                leadingText = primary,
                separator = "·",
                trailingText = "",
                trailingIsSelectProject = true,
            )
        } else {
            OrbitHeaderSubtitleParts(
                isSplit = false,
                leadingText = "",
                separator = "",
                trailingText = "",
                trailingIsSelectProject = true,
            )
        }
        OrbitHeaderSubtitleKind.SELECT_PROJECT -> OrbitHeaderSubtitleParts(
            isSplit = false,
            leadingText = "",
            separator = "",
            trailingText = "",
            trailingIsSelectProject = true,
        )
        else -> OrbitHeaderSubtitleParts(
            isSplit = false,
            leadingText = "",
            separator = "",
            trailingText = primary,
            trailingIsSelectProject = false,
        )
    }
}

fun isOrbitWorkspaceCwdUnset(activeCwd: String): Boolean {
    val clean = activeCwd.trim()
    if (clean.isEmpty()) return true
    return clean.replace('\\', '/').trimEnd('/') == "~"
}

fun orbitHeaderBasenameOfCwd(activeCwd: String): String {
    if (isOrbitWorkspaceCwdUnset(activeCwd)) return ""
    val normalized = activeCwd.trim().replace('\\', '/').trimEnd('/')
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

// --- Compact Host Label & Collision-Safe Disambiguation (Parity-4/5) ---

private const val MAX_FULL_FQDN_LENGTH = 24
private const val MIN_FQDN_LABEL_COUNT = 3
private const val MIN_KEPT_PREFIX_LENGTH = 2
private const val LOCAL_MDNS_SUFFIX = ".local"

@Immutable
data class OrbitHostLabelInput(
    val hostId: String,
    val displayName: String,
    val hostname: String = "",
    val fallbackEndpoint: String? = null,
)

/**
 * Compacts a single host label by preferring trimmed [displayName] over [hostname],
 * stripping a trailing case-insensitive `.local` suffix when the prefix has at least 2 characters,
 * and conservatively shortening multi-label FQDNs longer than 24 characters with >= 3 dot labels.
 * Raw IPv4/IPv6 addresses and names containing `:` or whitespace are returned trimmed verbatim.
 */
fun formatCompactHostLabel(displayName: String, hostname: String = ""): String {
    val trimmedDisplay = displayName.trim()
    val raw = trimmedDisplay.ifEmpty { hostname.trim() }
    return compactSingleHostLabel(raw)
}

/**
 * Computes collision-safe compact labels keyed by `hostId` across a fleet of paired hosts.
 * When distinct hosts collapse to the same compacted label (case-insensitively), keeps the
 * minimal distinguishing DNS labels (stripping shared trailing domain labels) or falls back
 * to a unique endpoint suffix or short `#hostId` tag.
 */
fun resolveDisambiguatedHostLabels(hosts: List<OrbitHostLabelInput>): Map<String, String> {
    if (hosts.isEmpty()) return emptyMap()

    val uniqueHosts = ArrayList<OrbitHostLabelInput>(hosts.size)
    val seenHostIds = HashSet<String>(hosts.size)
    for (host in hosts) {
        if (seenHostIds.add(host.hostId)) {
            uniqueHosts.add(host)
        }
    }

    val rawNames = uniqueHosts.map(::rawPrimaryHostName)
    val baseLabels = rawNames.map(::compactSingleHostLabel)

    if (uniqueHosts.size == 1) {
        return mapOf(uniqueHosts[0].hostId to baseLabels[0])
    }

    val labels = baseLabels.toMutableList()

    // Pass 1: Resolve collisions introduced by `.local` stripping or FQDN compaction via DNS labels.
    val baseBuckets = HashMap<String, MutableList<Int>>(uniqueHosts.size)
    for (index in uniqueHosts.indices) {
        val key = baseLabels[index].lowercase(Locale.ROOT)
        baseBuckets.getOrPut(key) { mutableListOf() }.add(index)
    }

    for (key in baseBuckets.keys.sorted()) {
        val indices = baseBuckets[key] ?: continue
        if (indices.size <= 1) continue

        val bucketSet = indices.toHashSet()
        val outsideLower = HashSet<String>(uniqueHosts.size * 2)
        for (idx in uniqueHosts.indices) {
            if (idx !in bucketSet) {
                outsideLower.add(labels[idx].lowercase(Locale.ROOT))
                outsideLower.add(rawNames[idx].lowercase(Locale.ROOT))
            }
        }

        val proposed = HashMap<Int, String>(indices.size)
        for (idx in indices) {
            val raw = rawNames[idx]
            val base = baseLabels[idx]
            if (raw == base || !isCompactableHostname(raw)) {
                proposed[idx] = base
                continue
            }
            val rawLower = raw.lowercase(Locale.ROOT)
            val distinctPeers = indices.mapNotNull { peerIdx ->
                if (peerIdx == idx) return@mapNotNull null
                val peerRaw = rawNames[peerIdx]
                if (peerRaw.isEmpty() || peerRaw.lowercase(Locale.ROOT) == rawLower) {
                    null
                } else {
                    peerRaw
                }
            }
            proposed[idx] = if (distinctPeers.isEmpty()) {
                base
            } else {
                stripSharedTrailingDomainLabels(raw, distinctPeers)
            }
        }

        for (idx in indices) {
            val candidate = proposed[idx] ?: baseLabels[idx]
            val lower = candidate.lowercase(Locale.ROOT)
            val rawLower = rawNames[idx].lowercase(Locale.ROOT)
            val hasDistinctRawCollision = indices.any { peerIdx ->
                peerIdx != idx &&
                    rawNames[peerIdx].lowercase(Locale.ROOT) != rawLower &&
                    (proposed[peerIdx] ?: baseLabels[peerIdx]).lowercase(Locale.ROOT) == lower
            }
            labels[idx] = if (lower in outsideLower || hasDistinctRawCollision) {
                rawNames[idx]
            } else {
                candidate
            }
        }
    }

    // Pass 2: Resolve remaining collisions (identical display/raw names) via endpoint or `#hostId`.
    val finalBuckets = HashMap<String, MutableList<Int>>(uniqueHosts.size)
    for (index in uniqueHosts.indices) {
        val key = labels[index].lowercase(Locale.ROOT)
        if (key.isNotEmpty()) {
            finalBuckets.getOrPut(key) { mutableListOf() }.add(index)
        }
    }

    for (key in finalBuckets.keys.sorted()) {
        val indices = finalBuckets[key] ?: continue
        if (indices.size <= 1) continue

        val bucketSet = indices.toHashSet()
        val outsideLower = HashSet<String>(uniqueHosts.size)
        for (idx in uniqueHosts.indices) {
            if (idx !in bucketSet) {
                outsideLower.add(labels[idx].lowercase(Locale.ROOT))
            }
        }

        val endpointCandidates = indices.mapNotNull { idx ->
            val suffix = endpointDisambiguationLabel(uniqueHosts[idx]) ?: return@mapNotNull null
            idx to "${labels[idx]} · $suffix"
        }

        if (endpointCandidates.size == indices.size) {
            val lowered = endpointCandidates.map { it.second.lowercase(Locale.ROOT) }
            val uniqueInBucket = lowered.toHashSet().size == lowered.size
            val clashesOutside = lowered.any { it in outsideLower }
            if (uniqueInBucket && !clashesOutside) {
                for ((idx, value) in endpointCandidates) {
                    labels[idx] = value
                }
                continue
            }
        }

        val tags = uniqueShortHostIdTags(
            hostIds = indices.map { uniqueHosts[it].hostId },
            baseLabels = indices.map { labels[it] },
            forbiddenLower = outsideLower,
        )
        for ((offset, idx) in indices.withIndex()) {
            val tag = tags[offset]
            if (tag.isNotEmpty()) {
                labels[idx] = "${labels[idx]} #$tag"
            }
        }
    }

    val result = LinkedHashMap<String, String>(uniqueHosts.size)
    for (idx in uniqueHosts.indices) {
        result[uniqueHosts[idx].hostId] = labels[idx]
    }
    return result
}

/**
 * Returns the compact, collision-safe display label for [host] within [allHosts].
 */
fun formatCompactHostLabelForHost(
    host: OrbitHostLabelInput,
    allHosts: List<OrbitHostLabelInput> = emptyList(),
): String {
    if (allHosts.isEmpty() || (allHosts.size == 1 && allHosts[0].hostId == host.hostId)) {
        return compactSingleHostLabel(rawPrimaryHostName(host))
    }
    val existingIndex = allHosts.indexOfFirst { it.hostId == host.hostId }
    val resolved = when {
        existingIndex >= 0 && allHosts[existingIndex] == host ->
            resolveDisambiguatedHostLabels(allHosts)[host.hostId]
        existingIndex >= 0 -> {
            val adjusted = allHosts.toMutableList()
            adjusted[existingIndex] = host
            resolveDisambiguatedHostLabels(adjusted)[host.hostId]
        }
        else -> resolveDisambiguatedHostLabels(allHosts + host)[host.hostId]
    }
    return resolved ?: compactSingleHostLabel(rawPrimaryHostName(host))
}

/**
 * Returns the compact, collision-safe display label for an [FfiHostCard] within [allHosts].
 */
fun formatCompactHostCardLabel(
    host: FfiHostCard,
    allHosts: List<FfiHostCard> = emptyList(),
): String {
    val target = host.toHostLabelInput()
    if (allHosts.isEmpty() || (allHosts.size == 1 && allHosts[0].hostId == host.hostId)) {
        return compactSingleHostLabel(rawPrimaryHostName(target))
    }
    return formatCompactHostLabelForHost(target, allHosts.map { it.toHostLabelInput() })
}

private fun sanitizeDirectEndpointsForLabel(endpoints: List<String>): List<String> {
    val cleaned = endpoints.mapNotNull { ep ->
        val trimmed = ep.trim()
        if (trimmed.isEmpty()) return@mapNotNull null
        val lower = trimmed.lowercase(Locale.ROOT)
        if (lower.contains("198.18.") || lower.contains("198.19.") || lower.contains("169.254.")) {
            null
        } else {
            trimmed
        }
    }
    return cleaned.ifEmpty { endpoints.mapNotNull { it.trim().takeIf { s -> s.isNotEmpty() } } }
}

private fun FfiHostCard.toHostLabelInput(): OrbitHostLabelInput {
    val custom = customDirectEndpoint?.trim()?.takeIf { it.isNotEmpty() }
    val primaryEndpoint = custom
        ?: sanitizeDirectEndpointsForLabel(directEndpoints).firstOrNull()
        ?: relayUrl?.trim()?.takeIf { it.isNotEmpty() }
    return OrbitHostLabelInput(
        hostId = hostId,
        displayName = displayName,
        hostname = hostname,
        fallbackEndpoint = primaryEndpoint,
    )
}

private fun rawPrimaryHostName(host: OrbitHostLabelInput): String {
    val display = host.displayName.trim()
    if (display.isNotEmpty()) return display
    val name = host.hostname.trim()
    if (name.isNotEmpty()) return name
    return host.hostId.trim()
}

private fun isCompactableHostname(clean: String): Boolean {
    if (clean.isEmpty()) return false
    if (clean.contains(':') || clean.any { it.isWhitespace() }) return false
    return !isIpv4Address(clean)
}

private fun compactSingleHostLabel(clean: String): String {
    if (!isCompactableHostname(clean)) return clean

    var working = clean
    if (working.endsWith(LOCAL_MDNS_SUFFIX, ignoreCase = true)) {
        val prefix = working.substring(0, working.length - LOCAL_MDNS_SUFFIX.length)
        if (prefix.length >= MIN_KEPT_PREFIX_LENGTH && !prefix.endsWith('.')) {
            working = prefix
        }
    }

    if (working.length > MAX_FULL_FQDN_LENGTH) {
        val parts = working.split('.')
        if (
            parts.size >= MIN_FQDN_LABEL_COUNT &&
            parts.all { it.isNotEmpty() } &&
            parts[0].length >= MIN_KEPT_PREFIX_LENGTH
        ) {
            return parts[0]
        }
    }
    return working
}

private fun stripSharedTrailingDomainLabels(target: String, peers: List<String>): String {
    val targetParts = target.split('.')
    if (targetParts.size <= 1 || !targetParts.all { it.isNotEmpty() }) {
        return target
    }
    var sharedSuffixCount = targetParts.size - 1
    for (peer in peers) {
        val peerParts = peer.split('.')
        if (peerParts.size <= 1 || !peerParts.all { it.isNotEmpty() }) {
            return target
        }
        val maxComparable = minOf(sharedSuffixCount, peerParts.size - 1)
        var matched = 0
        while (
            matched < maxComparable &&
            targetParts[targetParts.size - 1 - matched].lowercase(Locale.ROOT) ==
            peerParts[peerParts.size - 1 - matched].lowercase(Locale.ROOT)
        ) {
            matched += 1
        }
        sharedSuffixCount = matched
        if (sharedSuffixCount == 0) {
            return target
        }
    }
    val kept = targetParts.subList(0, targetParts.size - sharedSuffixCount).joinToString(".")
    return if (kept.length >= MIN_KEPT_PREFIX_LENGTH) kept else target
}

private fun endpointDisambiguationLabel(host: OrbitHostLabelInput): String? {
    val raw = host.fallbackEndpoint?.trim()?.takeIf { it.isNotEmpty() } ?: return null
    val normalized = if (raw.contains("://")) raw else "http://$raw"
    val uri = try {
        URI(normalized)
    } catch (_: URISyntaxException) {
        return null
    }
    val parsedHost = uri.host?.takeIf { it.isNotEmpty() } ?: return null
    val port = uri.port
    return if (port in 1..65535) "$parsedHost:$port" else parsedHost
}

private fun uniqueShortHostIdTags(
    hostIds: List<String>,
    baseLabels: List<String>,
    forbiddenLower: Set<String>,
): List<String> {
    val cleaned = hostIds.map { it.trim() }

    fun isValid(tags: List<String>): Boolean {
        if (!tags.all { it.isNotEmpty() }) return false
        val seen = HashSet<String>(tags.size)
        for (index in tags.indices) {
            val fullLower = "${baseLabels[index]} #${tags[index]}".lowercase(Locale.ROOT)
            if (fullLower in forbiddenLower || !seen.add(fullLower)) {
                return false
            }
        }
        return true
    }

    val prefix4 = cleaned.map { it.take(4) }
    if (isValid(prefix4)) return prefix4

    if (cleaned.all { it.length >= 4 }) {
        val suffix4 = cleaned.map { it.takeLast(4) }
        if (isValid(suffix4)) return suffix4
    }

    val maxLen = cleaned.maxOfOrNull { it.length } ?: 0
    for (length in listOf(6, 8, 12, 16, maxLen)) {
        if (length <= 4) continue
        val candidate = cleaned.map { it.take(length) }
        if (isValid(candidate)) return candidate
    }

    return cleaned
}

private fun isIpv4Address(host: String): Boolean {
    val parts = host.split('.')
    if (parts.size != 4) return false
    for (part in parts) {
        if (part.isEmpty() || part.length > 3) return false
        if (!part.all { it in '0'..'9' }) return false
        val value = part.toIntOrNull() ?: return false
        if (value !in 0..255) return false
    }
    return true
}

// --- Drawer Swipe vs Horizontal Scroll Gesture Arbitration (Parity-2) ---

enum class OrbitDrawerPanLock {
    UNDECIDED,
    ALLOW_DRAWER,
    LOCK_TO_HORIZONTAL_SCROLL,
}

object OrbitDrawerGestureArbitration {
    const val LEFT_EDGE_EPSILON_PX: Float = 0.5f
    private const val HORIZONTAL_DOMINANCE_RATIO: Float = 1.15f

    /**
     * Evaluates an opening drawer pan gesture at touch-start / first movement:
     * - If a competing horizontal scroller is scrolled past [LEFT_EDGE_EPSILON_PX] (`> 0.5f`),
     *   locks the entire gesture to horizontal scroll so mid-stroke reversals past `0` never yank
     *   the drawer open.
     * - If the user initially drags deeper into the scroller (`forwardDx < -0.5f`), locks the
     *   entire gesture to horizontal scroll even if the finger later reverses without lifting.
     * - If resting at the leading edge (`<= 0.5f`) with a fresh forward horizontal-dominant swipe
     *   (`forwardDx > 0 && |dx| > |dy| * 1.15`), allows the sidebar drawer to open.
     */
    fun evaluateOpenStart(
        hasHorizontalScrollRange: Boolean,
        leadingScrollOffsetPx: Float,
        dx: Float,
        dy: Float,
        isRtl: Boolean = false,
    ): OrbitDrawerPanLock {
        val forwardDx = if (isRtl) -dx else dx
        return evaluateDirectionalStart(
            hasHorizontalScrollRange = hasHorizontalScrollRange,
            edgeScrollOffsetPx = leadingScrollOffsetPx,
            drawerDirectionDx = forwardDx,
            dx = dx,
            dy = dy,
        )
    }

    /**
     * Symmetric arbitration rule for closing an already-open sidebar drawer over a horizontal
     * scrollable container.
     */
    fun evaluateCloseStart(
        hasHorizontalScrollRange: Boolean,
        trailingScrollOffsetPx: Float,
        dx: Float,
        dy: Float,
        isRtl: Boolean = false,
    ): OrbitDrawerPanLock {
        val forwardDx = if (isRtl) -dx else dx
        val backwardDx = -forwardDx
        return evaluateDirectionalStart(
            hasHorizontalScrollRange = hasHorizontalScrollRange,
            edgeScrollOffsetPx = trailingScrollOffsetPx,
            drawerDirectionDx = backwardDx,
            dx = dx,
            dy = dy,
        )
    }

    private fun evaluateDirectionalStart(
        hasHorizontalScrollRange: Boolean,
        edgeScrollOffsetPx: Float,
        drawerDirectionDx: Float,
        dx: Float,
        dy: Float,
    ): OrbitDrawerPanLock {
        if (!dx.isFinite() || !dy.isFinite()) return OrbitDrawerPanLock.UNDECIDED
        val isHorizontalDominant = abs(dx) > abs(dy) * HORIZONTAL_DOMINANCE_RATIO

        if (!hasHorizontalScrollRange) {
            return if (drawerDirectionDx > 0f && isHorizontalDominant) {
                OrbitDrawerPanLock.ALLOW_DRAWER
            } else {
                OrbitDrawerPanLock.UNDECIDED
            }
        }
        if (!edgeScrollOffsetPx.isFinite() || edgeScrollOffsetPx > LEFT_EDGE_EPSILON_PX) {
            return OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL
        }
        if (drawerDirectionDx < -LEFT_EDGE_EPSILON_PX) {
            return OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL
        }
        if (drawerDirectionDx > 0f && isHorizontalDominant && edgeScrollOffsetPx <= LEFT_EDGE_EPSILON_PX) {
            return OrbitDrawerPanLock.ALLOW_DRAWER
        }
        return OrbitDrawerPanLock.UNDECIDED
    }
}
