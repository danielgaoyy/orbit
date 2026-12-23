package dev.orbit.android.ui.sheets

import java.text.DecimalFormat
import java.text.DecimalFormatSymbols
import java.util.Locale
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import uniffi.orbit_ffi_uniffi.FfiProviderKind
import uniffi.orbit_ffi_uniffi.FfiProviderQuota
import uniffi.orbit_ffi_uniffi.FfiQuotaDepletionForecast
import uniffi.orbit_ffi_uniffi.FfiQuotaProbeStatus
import uniffi.orbit_ffi_uniffi.FfiQuotaWindow
import uniffi.orbit_ffi_uniffi.FfiUsageInsightsSnapshot

internal enum class MobileQuotaErrorCategory {
    AUTH_EXPIRED,
    RATE_LIMITED,
    TIMEOUT,
    BUSY,
    UNAVAILABLE,
    GENERIC,
}

internal enum class MobileQuotaWindowKind {
    FIVE_HOUR,
    WEEKLY,
    WEEKLY_OPUS,
    RATE_LIMIT,
    CUSTOM,
}

internal enum class MobileUsageBreakdownKind {
    PROVIDER,
    MODEL,
    PROJECT,
}

internal data class MobileQuotaWindowVm(
    val key: String,
    val rawLabel: String,
    val kind: MobileQuotaWindowKind,
    val fallbackLabel: String,
    val resetsAtRfc3339: String?,
    val paceDurationText: String?,
    val paceLikelyExhaust: Boolean,
    val isUnknown: Boolean,
    val remainingPercent: Float,
    val remainingPercentRounded: Int,
)

internal data class MobileQuotaWindowGroupVm(
    val key: String,
    val groupHeading: String?,
    val windows: List<MobileQuotaWindowVm>,
)

internal data class MobileProviderQuotaVm(
    val key: String,
    val provider: FfiProviderKind,
    val providerLabel: String,
    val normalizedSlotId: String,
    val showSlotBadge: Boolean,
    val isDefaultSlot: Boolean,
    val slotBadgeText: String,
    val accountLabel: String?,
    val creditsText: String?,
    val windowGroups: List<MobileQuotaWindowGroupVm>,
)

internal data class MobileQuotaErrorVm(
    val key: String,
    val provider: FfiProviderKind,
    val providerLabel: String,
    val normalizedSlotId: String,
    val showSlotBadge: Boolean,
    val isDefaultSlot: Boolean,
    val slotBadgeText: String,
    val accountLabel: String?,
    val errorCategory: MobileQuotaErrorCategory,
)

internal data class MobilePartitionedQuotasVm(
    val active: List<MobileProviderQuotaVm>,
    val errors: List<MobileQuotaErrorVm>,
    val inactiveCount: Int,
)

internal data class MobileSpendOverviewVm(
    val totalCostText: String,
    val perActiveDayText: String?,
    val cacheSavingsText: String?,
    val totalTokensCompact: String,
    val totalTurns: Int,
    val hasActivity: Boolean,
)

internal data class MobileUsageBreakdownRowVm(
    val key: String,
    val label: String,
    val provider: FfiProviderKind?,
    val valueText: String,
    val compactTokens: String,
    val turns: Int,
    val shareText: String,
    val barFraction: Float,
)

internal fun providerKindSlug(kind: FfiProviderKind): String =
    when (kind) {
        FfiProviderKind.CLAUDE_CODE -> "claude_code"
        FfiProviderKind.CODEX -> "codex"
        FfiProviderKind.ANTIGRAVITY -> "antigravity"
        FfiProviderKind.GEMINI_CLI -> "gemini_cli"
        FfiProviderKind.OPEN_CODE -> "open_code"
        FfiProviderKind.CURSOR_AGENT -> "cursor_agent"
        FfiProviderKind.COPILOT -> "copilot"
        FfiProviderKind.GOOSE -> "goose"
        FfiProviderKind.PI -> "pi"
        FfiProviderKind.KIMI -> "kimi"
        FfiProviderKind.CLINE -> "cline"
        FfiProviderKind.MISTRAL_VIBE -> "mistral_vibe"
        FfiProviderKind.AUGMENT -> "augment"
        FfiProviderKind.DSH -> "dsh"
        FfiProviderKind.ACP -> "acp"
    }

internal fun providerKindFromSlug(raw: String): FfiProviderKind =
    when (raw.trim().lowercase(Locale.ROOT)) {
        "claude_code", "claude" -> FfiProviderKind.CLAUDE_CODE
        "codex" -> FfiProviderKind.CODEX
        "antigravity", "agy" -> FfiProviderKind.ANTIGRAVITY
        "gemini_cli", "gemini" -> FfiProviderKind.GEMINI_CLI
        "open_code", "opencode" -> FfiProviderKind.OPEN_CODE
        "cursor_agent", "cursor" -> FfiProviderKind.CURSOR_AGENT
        "copilot" -> FfiProviderKind.COPILOT
        "goose" -> FfiProviderKind.GOOSE
        "pi" -> FfiProviderKind.PI
        "kimi" -> FfiProviderKind.KIMI
        "cline" -> FfiProviderKind.CLINE
        "mistral_vibe" -> FfiProviderKind.MISTRAL_VIBE
        "augment" -> FfiProviderKind.AUGMENT
        "dsh" -> FfiProviderKind.DSH
        else -> FfiProviderKind.ACP
    }

internal fun formatMobileUsageUsd(amount: Double): String {
    if (!amount.isFinite() || amount <= 0.0) return "$0.00"
    if (amount < 0.01) return String.format(Locale.US, "$%.4f", amount)
    val df = DecimalFormat("#,##0.00", DecimalFormatSymbols(Locale.US))
    return "$${df.format(amount)}"
}

internal fun formatMobileUsageTokenCompact(count: ULong): String {
    val n = count.toDouble()
    return when {
        n >= 1_000_000_000.0 -> String.format(Locale.US, "%.2fB", n / 1_000_000_000.0)
        n >= 1_000_000.0 -> String.format(Locale.US, "%.2fM", n / 1_000_000.0)
        n >= 1_000.0 -> String.format(Locale.US, "%.1fk", n / 1_000.0)
        else -> count.toString()
    }
}

internal fun formatMobileCompactDurationSecs(secs: ULong): String {
    if (secs == 0uL) return "<1m"
    val mins = max(1, (secs.toDouble() / 60.0).roundToInt())
    if (mins < 60) return "${mins}m"
    val hours = mins / 60
    val remMins = mins % 60
    if (hours < 24) {
        return if (remMins > 0) "${hours}h ${remMins}m" else "${hours}h"
    }
    val days = hours / 24
    val remHours = hours % 24
    return if (remHours > 0) "${days}d ${remHours}h" else "${days}d"
}

internal fun normalizeMobileAccountSlotId(raw: String?): String {
    val trimmed = raw?.trim().orEmpty()
    return if (trimmed.isEmpty() || trimmed == "default") "" else trimmed
}

private fun canonicalProviderRank(slug: String): Int =
    when (slug.trim().lowercase(Locale.ROOT)) {
        "antigravity", "agy" -> 0
        "codex" -> 1
        "claude_code", "claude" -> 2
        "pi" -> 3
        else -> 4
    }

private fun compareNormalizedSlotIds(aRaw: String, bRaw: String): Int {
    val a = normalizeMobileAccountSlotId(aRaw)
    val b = normalizeMobileAccountSlotId(bRaw)
    if (a == b) return 0
    if (a.isEmpty()) return -1
    if (b.isEmpty()) return 1
    val aNum = if (a.startsWith("slot_")) a.removePrefix("slot_").toLongOrNull() else null
    val bNum = if (b.startsWith("slot_")) b.removePrefix("slot_").toLongOrNull() else null
    if (aNum != null && bNum != null) {
        if (aNum != bNum) return aNum.compareTo(bNum)
        return a.compareTo(b)
    }
    if (aNum != null) return -1
    if (bNum != null) return 1
    return a.compareTo(b)
}

private val canonicalQuotaComparator = Comparator<FfiProviderQuota> { a, b ->
    val aSlug = providerKindSlug(a.provider)
    val bSlug = providerKindSlug(b.provider)
    val rankCmp = canonicalProviderRank(aSlug).compareTo(canonicalProviderRank(bSlug))
    if (rankCmp != 0) return@Comparator rankCmp
    val slugCmp = aSlug.compareTo(bSlug)
    if (slugCmp != 0) return@Comparator slugCmp
    val slotCmp = compareNormalizedSlotIds(a.accountSlotId.orEmpty(), b.accountSlotId.orEmpty())
    if (slotCmp != 0) return@Comparator slotCmp
    val aLbl = a.accountLabel?.trim()?.lowercase(Locale.ROOT).orEmpty()
    val bLbl = b.accountLabel?.trim()?.lowercase(Locale.ROOT).orEmpty()
    aLbl.compareTo(bLbl)
}

internal fun resolveMobileQuotaErrorCategory(rawError: String?): MobileQuotaErrorCategory {
    val lower = rawError?.trim()?.lowercase(Locale.ROOT).orEmpty()
    return when {
        lower.contains("401") ||
            lower.contains("403") ||
            lower.contains("unauthorized") ||
            lower.contains("invalid_grant") ||
            lower.contains("revoked") ||
            lower.contains("expired") -> MobileQuotaErrorCategory.AUTH_EXPIRED
        lower.contains("429") ||
            lower.contains("rate limit") ||
            lower.contains("too many requests") -> MobileQuotaErrorCategory.RATE_LIMITED
        lower.contains("timed out") || lower.contains("timeout") -> MobileQuotaErrorCategory.TIMEOUT
        lower.contains("already in progress") -> MobileQuotaErrorCategory.BUSY
        lower.contains("http 5") ||
            lower.contains("network") ||
            lower.contains("dns") ||
            lower.contains("connect") ||
            lower.contains("error sending request") ||
            lower.contains("failed to send") -> MobileQuotaErrorCategory.UNAVAILABLE
        else -> MobileQuotaErrorCategory.GENERIC
    }
}

private fun isRedundantProviderPrefix(providerSlug: String, prefixLower: String): Boolean =
    when (providerSlug) {
        "codex" -> prefixLower == "codex"
        "claude_code", "claude" ->
            prefixLower == "claude" || prefixLower == "claude code" || prefixLower == "claude_code"
        "antigravity", "agy" -> prefixLower == "antigravity" || prefixLower == "agy"
        "gemini_cli" -> prefixLower == "gemini cli" || prefixLower == "gemini_cli"
        else -> false
    }

private fun stripSuffixInsensitive(text: String, suffix: String): String {
    if (text.length < suffix.length) return text
    return if (text.endsWith(suffix, ignoreCase = true)) {
        text.substring(0, text.length - suffix.length).trim()
    } else {
        text
    }
}

private fun classifyWindowKind(cleanedLower: String): MobileQuotaWindowKind =
    when (cleanedLower) {
        "five hour", "five-hour", "5-hour", "5 hour", "5h", "5-h", "five hour limit", "5-hour limit" ->
            MobileQuotaWindowKind.FIVE_HOUR
        "weekly", "7-day", "7 day", "7d", "seven day", "weekly limit" ->
            MobileQuotaWindowKind.WEEKLY
        "weekly opus", "7-day opus", "seven day opus", "opus weekly", "opus weekly limit" ->
            MobileQuotaWindowKind.WEEKLY_OPUS
        "rate", "rate limit" -> MobileQuotaWindowKind.RATE_LIMIT
        else -> MobileQuotaWindowKind.CUSTOM
    }

private fun windowKindRank(kind: MobileQuotaWindowKind): Int =
    when (kind) {
        MobileQuotaWindowKind.FIVE_HOUR -> 0
        MobileQuotaWindowKind.WEEKLY -> 1
        MobileQuotaWindowKind.WEEKLY_OPUS -> 2
        MobileQuotaWindowKind.RATE_LIMIT -> 3
        MobileQuotaWindowKind.CUSTOM -> 4
    }

private fun groupHeadingRank(heading: String?): Int =
    when (heading) {
        "Gemini Models" -> 0
        "Claude & GPT Models" -> 1
        else -> 100
    }

private data class ParsedMobileQuotaWindow(
    val rawLabel: String,
    val groupHeading: String?,
    val kind: MobileQuotaWindowKind,
    val fallbackLabel: String,
    val originalIdx: Int,
    val window: FfiQuotaWindow,
)

private fun parseQuotaWindow(
    providerSlug: String,
    window: FfiQuotaWindow,
    originalIdx: Int,
): ParsedMobileQuotaWindow {
    val trimmed = window.label.trim()
    val sepIdx = trimmed.indexOf('·')
    var rawPrefix: String? = null
    var rawRest = trimmed
    if (sepIdx > 0) {
        val left = trimmed.substring(0, sepIdx).trim()
        val right = trimmed.substring(sepIdx + 1).trim()
        if (left.isNotEmpty() && right.isNotEmpty()) {
            rawPrefix = left
            rawRest = right
        }
    }
    val groupHeading = rawPrefix?.let { prefix ->
        val lower = prefix.lowercase(Locale.ROOT)
        when {
            isRedundantProviderPrefix(providerSlug, lower) -> null
            lower == "claude and gpt models" -> "Claude & GPT Models"
            else -> prefix
        }
    }
    var cleaned = stripSuffixInsensitive(rawRest, " limit remaining")
    cleaned = stripSuffixInsensitive(cleaned, " remaining")
    val withoutWindow = stripSuffixInsensitive(cleaned, " window")
    if (withoutWindow.isNotEmpty()) {
        cleaned = withoutWindow
    }
    val kind = classifyWindowKind(cleaned.lowercase(Locale.ROOT))
    val fallback = cleaned.ifEmpty { rawRest.ifEmpty { window.label } }
    return ParsedMobileQuotaWindow(
        rawLabel = window.label,
        groupHeading = groupHeading,
        kind = kind,
        fallbackLabel = fallback,
        originalIdx = originalIdx,
        window = window,
    )
}

internal fun projectMobileQuotas(
    rawQuotas: List<FfiProviderQuota>,
    forecasts: List<FfiQuotaDepletionForecast>,
): MobilePartitionedQuotasVm {
    val deduped = mutableListOf<FfiProviderQuota>()
    val indexByKey = mutableMapOf<String, Int>()
    for (q in rawQuotas) {
        val slug = providerKindSlug(q.provider)
        val normSlot = normalizeMobileAccountSlotId(q.accountSlotId)
        val key = "$slug::$normSlot"
        val existingIdx = indexByKey[key]
        if (existingIdx != null) {
            deduped[existingIdx] = q
        } else {
            indexByKey[key] = deduped.size
            deduped.add(q)
        }
    }

    val activeRaw = mutableListOf<FfiProviderQuota>()
    val errorRaw = mutableListOf<FfiProviderQuota>()
    var inactiveCount = 0

    for (q in deduped) {
        when (q.status) {
            FfiQuotaProbeStatus.READY -> {
                if (q.windows.isNotEmpty() || q.creditsRemaining != null) {
                    activeRaw.add(q)
                } else {
                    inactiveCount += 1
                }
            }
            FfiQuotaProbeStatus.ERROR -> errorRaw.add(q)
            FfiQuotaProbeStatus.UNAUTHENTICATED, FfiQuotaProbeStatus.UNSUPPORTED_AUTH -> {
                inactiveCount += 1
            }
        }
    }

    activeRaw.sortWith(canonicalQuotaComparator)
    errorRaw.sortWith(canonicalQuotaComparator)

    val visibleCountByProvider = mutableMapOf<String, Int>()
    for (q in activeRaw) {
        val slug = providerKindSlug(q.provider)
        visibleCountByProvider[slug] = (visibleCountByProvider[slug] ?: 0) + 1
    }
    for (q in errorRaw) {
        val slug = providerKindSlug(q.provider)
        visibleCountByProvider[slug] = (visibleCountByProvider[slug] ?: 0) + 1
    }

    val forecastMap = mutableMapOf<String, FfiQuotaDepletionForecast>()
    for (fc in forecasts) {
        val pSlug = fc.provider.trim().lowercase(Locale.ROOT)
        val normSlot = normalizeMobileAccountSlotId(fc.accountSlotId)
        forecastMap["$pSlug::$normSlot::${fc.windowLabel}"] = fc
        if (normSlot.isNotEmpty()) {
            val fallbackKey = "$pSlug::::${fc.windowLabel}"
            if (!forecastMap.containsKey(fallbackKey)) {
                forecastMap[fallbackKey] = fc
            }
        }
    }

    val active = activeRaw.map { q ->
        val pSlug = providerKindSlug(q.provider)
        val normSlot = normalizeMobileAccountSlotId(q.accountSlotId)
        val slotKey = normSlot.ifEmpty { "default" }
        val multiAccount = (visibleCountByProvider[pSlug] ?: 0) >= 2
        val creditsText = q.creditsRemaining?.takeIf { it.isFinite() }?.let(::formatMobileUsageUsd)

        val groupedOrder = mutableListOf<String?>()
        val groupedMap = mutableMapOf<String, MutableList<ParsedMobileQuotaWindow>>()
        q.windows.forEachIndexed { idx, win ->
            val parsed = parseQuotaWindow(pSlug, win, idx)
            val mapKey = parsed.groupHeading ?: "__default__"
            if (!groupedMap.containsKey(mapKey)) {
                groupedOrder.add(parsed.groupHeading)
                groupedMap[mapKey] = mutableListOf()
            }
            groupedMap[mapKey]?.add(parsed)
        }

        val sortedGroups = groupedOrder
            .withIndex()
            .sortedWith(compareBy<IndexedValue<String?>> { groupHeadingRank(it.value) }.thenBy { it.index })
            .map { it.value }

        val windowGroups = sortedGroups.map { heading ->
            val mapKey = heading ?: "__default__"
            val sortedWins = groupedMap[mapKey].orEmpty()
                .sortedWith(compareBy<ParsedMobileQuotaWindow> { windowKindRank(it.kind) }.thenBy { it.originalIdx })
            val vms = sortedWins.mapIndexed { wIdx, parsed ->
                val w = parsed.window
                val isUnknown = w.unknown || !w.usedPercent.isFinite()
                val remaining = if (isUnknown) 0f else (100f - w.usedPercent).coerceIn(0f, 100f)
                val rounded = remaining.roundToInt()
                val fc = forecastMap["$pSlug::$normSlot::${parsed.rawLabel}"]
                    ?: forecastMap["$pSlug::::${parsed.rawLabel}"]
                val hasPace = !isUnknown &&
                    fc != null &&
                    fc.estimatedDepletionSecs != null &&
                    fc.burnRatePctPerHour > 0.01
                val paceDuration = if (hasPace) {
                    fc?.estimatedDepletionSecs?.let(::formatMobileCompactDurationSecs)
                } else {
                    null
                }
                MobileQuotaWindowVm(
                    key = "qw::$pSlug::$slotKey::${parsed.rawLabel}::$wIdx",
                    rawLabel = parsed.rawLabel,
                    kind = parsed.kind,
                    fallbackLabel = parsed.fallbackLabel,
                    resetsAtRfc3339 = w.resetsAtRfc3339?.takeIf { it.isNotBlank() },
                    paceDurationText = paceDuration,
                    paceLikelyExhaust = hasPace && (fc?.likelyToExhaustBeforeReset == true),
                    isUnknown = isUnknown,
                    remainingPercent = remaining,
                    remainingPercentRounded = rounded,
                )
            }
            MobileQuotaWindowGroupVm(
                key = "qg::$pSlug::$slotKey::$mapKey",
                groupHeading = heading,
                windows = vms,
            )
        }

        MobileProviderQuotaVm(
            key = "pq::$pSlug::$slotKey",
            provider = q.provider,
            providerLabel = q.providerLabel,
            normalizedSlotId = normSlot,
            showSlotBadge = multiAccount,
            isDefaultSlot = normSlot.isEmpty(),
            slotBadgeText = normSlot,
            accountLabel = q.accountLabel?.trim()?.takeIf { it.isNotEmpty() },
            creditsText = creditsText,
            windowGroups = windowGroups,
        )
    }

    val errors = errorRaw.map { q ->
        val pSlug = providerKindSlug(q.provider)
        val normSlot = normalizeMobileAccountSlotId(q.accountSlotId)
        val slotKey = normSlot.ifEmpty { "default" }
        val multiAccount = (visibleCountByProvider[pSlug] ?: 0) >= 2
        MobileQuotaErrorVm(
            key = "pe::$pSlug::$slotKey",
            provider = q.provider,
            providerLabel = q.providerLabel,
            normalizedSlotId = normSlot,
            showSlotBadge = multiAccount,
            isDefaultSlot = normSlot.isEmpty(),
            slotBadgeText = normSlot,
            accountLabel = q.accountLabel?.trim()?.takeIf { it.isNotEmpty() },
            errorCategory = resolveMobileQuotaErrorCategory(q.error),
        )
    }

    return MobilePartitionedQuotasVm(
        active = active,
        errors = errors,
        inactiveCount = inactiveCount,
    )
}

internal fun buildMobileSpendOverview(
    snap: FfiUsageInsightsSnapshot?,
    selectedDays: Int,
): MobileSpendOverviewVm? {
    if (snap == null) return null
    val totalTokens = snap.totalInputTokens +
        snap.totalOutputTokens +
        snap.totalCacheReadTokens +
        snap.totalCacheWriteTokens
    val activeDays = snap.daily.count { it.turns > 0u || it.costUsd > 0.0 }
    val divisor = max(1, if (activeDays > 0) activeDays else selectedDays)
    val hasPositiveCost = snap.totalCostUsd.isFinite() && snap.totalCostUsd > 0.0
    val hasCacheSavings = snap.totalCacheSavingsUsd.isFinite() && snap.totalCacheSavingsUsd >= 0.01
    return MobileSpendOverviewVm(
        totalCostText = formatMobileUsageUsd(snap.totalCostUsd),
        perActiveDayText = if (hasPositiveCost) formatMobileUsageUsd(snap.totalCostUsd / divisor.toDouble()) else null,
        cacheSavingsText = if (hasCacheSavings) formatMobileUsageUsd(snap.totalCacheSavingsUsd) else null,
        totalTokensCompact = formatMobileUsageTokenCompact(totalTokens),
        totalTurns = snap.totalTurns.toInt(),
        hasActivity = hasPositiveCost ||
            totalTokens > 0uL ||
            snap.totalTurns > 0u ||
            snap.byModel.isNotEmpty() ||
            snap.byProject.isNotEmpty(),
    )
}

internal fun buildMobileBreakdownRows(
    snap: FfiUsageInsightsSnapshot?,
    view: MobileUsageBreakdownKind,
    formatProviderName: (String) -> String,
    basenameOfPath: (String) -> String,
): List<MobileUsageBreakdownRowVm> {
    if (snap == null) return emptyList()
    data class Acc(
        val id: String,
        val label: String,
        val provider: FfiProviderKind?,
        var cost: Double,
        var tokens: ULong,
        var turns: Int,
    )

    val acc = mutableListOf<Acc>()
    when (view) {
        MobileUsageBreakdownKind.PROJECT -> {
            for (p in snap.byProject) {
                val base = basenameOfPath(p.workspaceCwd)
                acc.add(
                    Acc(
                        id = "proj::${p.workspaceCwd}",
                        label = base.ifEmpty { p.workspaceCwd },
                        provider = null,
                        cost = p.costUsd,
                        tokens = p.totalTokens,
                        turns = p.turns.toInt(),
                    )
                )
            }
        }
        MobileUsageBreakdownKind.MODEL -> {
            for (m in snap.byModel) {
                val toks = m.inputTokens + m.outputTokens + m.cacheReadTokens + m.cacheWriteTokens
                acc.add(
                    Acc(
                        id = "model::${m.provider}::${m.model}",
                        label = m.model,
                        provider = providerKindFromSlug(m.provider),
                        cost = m.costUsd,
                        tokens = toks,
                        turns = m.turns.toInt(),
                    )
                )
            }
        }
        MobileUsageBreakdownKind.PROVIDER -> {
            val byProv = mutableMapOf<String, Acc>()
            for (m in snap.byModel) {
                val key = m.provider.trim().lowercase(Locale.ROOT)
                val toks = m.inputTokens + m.outputTokens + m.cacheReadTokens + m.cacheWriteTokens
                val existing = byProv[key]
                if (existing != null) {
                    existing.cost += m.costUsd
                    existing.tokens += toks
                    existing.turns += m.turns.toInt()
                } else {
                    val created = Acc(
                        id = "prov::$key",
                        label = formatProviderName(m.provider),
                        provider = providerKindFromSlug(m.provider),
                        cost = m.costUsd,
                        tokens = toks,
                        turns = m.turns.toInt(),
                    )
                    byProv[key] = created
                    acc.add(created)
                }
            }
        }
    }

    val costSum = acc.sumOf { it.cost }
    val tokenSum = acc.sumOf { it.tokens.toDouble() }
    val useCost = costSum > 0.0
    acc.sortWith(
        compareByDescending<Acc> { if (useCost) it.cost else it.tokens.toDouble() }
            .thenBy { it.label }
    )

    val totalMetric = if (useCost) costSum else tokenSum
    val peakMetric = acc.firstOrNull()?.let { if (useCost) it.cost else it.tokens.toDouble() } ?: 0.0

    return acc.map { row ->
        val rowMetric = if (useCost) row.cost else row.tokens.toDouble()
        val ratio = if (totalMetric > 0.0) rowMetric / totalMetric else 0.0
        val shareText = when {
            !ratio.isFinite() || ratio <= 0.0 -> "0%"
            ratio * 100.0 < 1.0 -> "<1%"
            else -> "${(ratio * 100.0).roundToInt()}%"
        }
        val barFraction = if (peakMetric > 0.0) {
            min(1f, max(0f, (rowMetric / peakMetric).toFloat()))
        } else {
            0f
        }
        MobileUsageBreakdownRowVm(
            key = row.id,
            label = row.label,
            provider = row.provider,
            valueText = if (useCost) formatMobileUsageUsd(row.cost) else formatMobileUsageTokenCompact(row.tokens),
            compactTokens = formatMobileUsageTokenCompact(row.tokens),
            turns = row.turns,
            shareText = shareText,
            barFraction = barFraction,
        )
    }
}
