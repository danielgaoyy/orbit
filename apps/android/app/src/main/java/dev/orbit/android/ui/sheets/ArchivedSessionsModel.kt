package dev.orbit.android.ui.sheets

import java.time.Instant
import java.time.ZoneId

enum class ArchivedTimeBucket {
    TODAY,
    THIS_WEEK,
    EARLIER,
}

data class ArchivedSessionProjectionInput(
    val id: String,
    val hostId: String,
    val hostCompactLabel: String,
    val hostDisplayName: String,
    val hostname: String,
    val agentId: String,
    val title: String,
    val cwd: String,
    val handle: String? = null,
    val model: String? = null,
    val providerLabel: String,
    val timestampMs: Long?,
)

data class ArchivedBucketSection(
    val bucket: ArchivedTimeBucket,
    val ids: List<String>,
)

data class ArchivedSessionsProjection(
    val totalCount: Int,
    val filteredCount: Int,
    val effectiveHostFilterId: String,
    val effectiveProjectFilter: String,
    val projectOptions: List<String>,
    val filteredIds: List<String>,
    val sections: List<ArchivedBucketSection>,
)

internal fun extractArchivedProjectFolder(cwd: String): String {
    val normalized = cwd.trim().replace('\\', '/').trimEnd('/')
    if (normalized.isEmpty()) return ""
    val slash = normalized.lastIndexOf('/')
    return if (slash >= 0) normalized.substring(slash + 1).trim() else normalized
}

/**
 * Classifies an epoch millisecond timestamp into Today / This Week (last 7 calendar days) / Earlier,
 * matching Desktop `archived-section.tsx`, HarmonyOS `OrbitArchivedSessionsModel.ets`, and iOS `OrbitArchivedSessionsLogic`.
 */
fun classifyArchivedTimeBucket(
    timestampMs: Long?,
    nowMs: Long = System.currentTimeMillis(),
    zoneId: ZoneId = ZoneId.systemDefault(),
): ArchivedTimeBucket {
    if (timestampMs == null || timestampMs <= 0L) {
        return ArchivedTimeBucket.EARLIER
    }
    val todayDate = Instant.ofEpochMilli(nowMs).atZone(zoneId).toLocalDate()
    val todayStartMs = todayDate.atStartOfDay(zoneId).toInstant().toEpochMilli()
    if (timestampMs >= todayStartMs) {
        return ArchivedTimeBucket.TODAY
    }
    val weekStartMs = todayDate.minusDays(6).atStartOfDay(zoneId).toInstant().toEpochMilli()
    if (timestampMs >= weekStartMs) {
        return ArchivedTimeBucket.THIS_WEEK
    }
    return ArchivedTimeBucket.EARLIER
}

/**
 * Pure projection pipeline for the full-screen Archived Sessions page:
 * 1. Deduplicates by `id` while preserving incoming recency order.
 * 2. Scopes by optional `hostFilterId`, computes sorted unique project folder options in that scope,
 *    and resets stale project filters automatically when switching hosts.
 * 3. Applies project and search query filters, then buckets into Today / This Week / Earlier.
 */
fun projectArchivedSessions(
    items: List<ArchivedSessionProjectionInput>,
    query: String,
    hostFilterId: String,
    projectFilter: String,
    validHostIds: Set<String>? = null,
    nowMs: Long = System.currentTimeMillis(),
    zoneId: ZoneId = ZoneId.systemDefault(),
): ArchivedSessionsProjection {
    val uniqueItems = items.distinctBy { it.id }
    val cleanHost = hostFilterId.trim()
    val effectiveHost = if (cleanHost.isNotEmpty() && (validHostIds == null || cleanHost in validHostIds)) {
        cleanHost
    } else {
        ""
    }
    val cleanProject = projectFilter.trim()
    val needle = query.trim().lowercase()

    val projectSet = LinkedHashSet<String>()
    val scoped = ArrayList<Pair<ArchivedSessionProjectionInput, String>>(uniqueItems.size)
    for (item in uniqueItems) {
        if (effectiveHost.isNotEmpty() && item.hostId != effectiveHost) {
            continue
        }
        val folder = extractArchivedProjectFolder(item.cwd)
        if (folder.isNotEmpty()) {
            projectSet.add(folder)
        }
        scoped.add(item to folder)
    }

    val projectOptions = projectSet.sortedWith(String.CASE_INSENSITIVE_ORDER)
    val effectiveProject = if (cleanProject.isNotEmpty() && cleanProject in projectSet) {
        cleanProject
    } else {
        ""
    }

    val filteredIds = ArrayList<String>()
    val todayIds = ArrayList<String>()
    val weekIds = ArrayList<String>()
    val earlierIds = ArrayList<String>()

    for ((item, folder) in scoped) {
        if (effectiveProject.isNotEmpty() && folder != effectiveProject) {
            continue
        }
        if (needle.isNotEmpty()) {
            val matched = item.title.lowercase().contains(needle) ||
                item.cwd.lowercase().contains(needle) ||
                folder.lowercase().contains(needle) ||
                (item.handle?.lowercase()?.contains(needle) == true) ||
                (item.model?.lowercase()?.contains(needle) == true) ||
                item.providerLabel.lowercase().contains(needle) ||
                item.hostCompactLabel.lowercase().contains(needle) ||
                item.hostDisplayName.lowercase().contains(needle) ||
                item.hostname.lowercase().contains(needle)
            if (!matched) {
                continue
            }
        }
        filteredIds.add(item.id)
        when (classifyArchivedTimeBucket(item.timestampMs, nowMs = nowMs, zoneId = zoneId)) {
            ArchivedTimeBucket.TODAY -> todayIds.add(item.id)
            ArchivedTimeBucket.THIS_WEEK -> weekIds.add(item.id)
            ArchivedTimeBucket.EARLIER -> earlierIds.add(item.id)
        }
    }

    val sections = buildList {
        if (todayIds.isNotEmpty()) {
            add(ArchivedBucketSection(ArchivedTimeBucket.TODAY, todayIds))
        }
        if (weekIds.isNotEmpty()) {
            add(ArchivedBucketSection(ArchivedTimeBucket.THIS_WEEK, weekIds))
        }
        if (earlierIds.isNotEmpty()) {
            add(ArchivedBucketSection(ArchivedTimeBucket.EARLIER, earlierIds))
        }
    }

    return ArchivedSessionsProjection(
        totalCount = uniqueItems.size,
        filteredCount = filteredIds.size,
        effectiveHostFilterId = effectiveHost,
        effectiveProjectFilter = effectiveProject,
        projectOptions = projectOptions,
        filteredIds = filteredIds,
        sections = sections,
    )
}
