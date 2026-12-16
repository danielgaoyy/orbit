package dev.orbit.android.ui.stage

import androidx.compose.runtime.Immutable
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.isForegroundRunning
import dev.orbit.android.store.isSessionInFlight
import dev.orbit.android.ui.theme.OrbitSpacing
import java.lang.ref.WeakReference
import java.util.Locale
import uniffi.orbit_ffi_uniffi.FfiAgentCard
import uniffi.orbit_ffi_uniffi.FfiAgentMessageKind
import uniffi.orbit_ffi_uniffi.FfiAgentMessageVisibility
import uniffi.orbit_ffi_uniffi.FfiDiagramKind
import uniffi.orbit_ffi_uniffi.FfiProviderSubagentStatus
import uniffi.orbit_ffi_uniffi.FfiRichBlock
import uniffi.orbit_ffi_uniffi.FfiStageTurn
import uniffi.orbit_ffi_uniffi.FfiStepDisplayMode
import uniffi.orbit_ffi_uniffi.FfiTimelineItem
import uniffi.orbit_ffi_uniffi.FfiToolStatus
import uniffi.orbit_ffi_uniffi.FfiTurnFileDiffSummary
import uniffi.orbit_ffi_uniffi.FfiTurnFoldHint
import uniffi.orbit_ffi_uniffi.FfiTurnLiveSegment
import uniffi.orbit_ffi_uniffi.detectDiagramKind

const val ORBIT_STAGE_PREFETCH_MIN_ROWS: Int = 6
const val ORBIT_STAGE_PREFETCH_MAX_ROWS: Int = 14
const val ORBIT_STAGE_PREFETCH_FALLBACK_ROWS: Int = 8

const val STAGE_LONG_STEP_LIST_THRESHOLD: Int = 12
const val STAGE_RECENT_VISIBLE_STEP_COUNT: Int = 8
const val STEP_GROUP_AUTO_COLLAPSE_DELAY_MS: Long = 300L

/**
 * Computes the ~1-screen older-history prefetch threshold in flattened stage rows from the
 * currently visible viewport span (`H-10`). Always clamped to `[6, 14]` with fallback `8`.
 */
fun computeOlderPrefetchThresholdRows(visibleRowSpan: Int): Int {
    if (visibleRowSpan <= 0) return ORBIT_STAGE_PREFETCH_FALLBACK_ROWS
    return visibleRowSpan.coerceIn(ORBIT_STAGE_PREFETCH_MIN_ROWS, ORBIT_STAGE_PREFETCH_MAX_ROWS)
}

enum class StageRowContentType {
    PROMPT,
    AGENT_MESSAGE,
    STEP_GROUP,
    THINKING,
    TOOL,
    MARKDOWN_PROSE,
    MARKDOWN_CODE,
    MARKDOWN_TABLE,
    MARKDOWN_MATH,
    MARKDOWN_MEDIA,
    MARKDOWN_DIVIDER,
    DIAGRAM,
    CHANGES_BAR,
    TURN_FOOTER,
    WAKEUP,
    COMPACTION,
    NOTICE,
    WORKING,
}

enum class StepDisclosureMode {
    WORKED,
    ACTIVITY,
}

@Immutable
data class StepFoldSlice(
    val totalSteps: Int,
    val threshold: Int,
    val recentVisible: Int,
    val hiddenCount: Int,
    val startIndex: Int,
    val isCollapsible: Boolean,
    val trailingFailureStart: Int?,
)

/**
 * Fine-grained typed row hierarchy for the virtualized Stage `LazyColumn` (`H-09`).
 *
 * Every content row is keyed by globally stable `(itemKey, blockKey)` — NEVER volatile
 * `turn.key` (`turn-init-*`) — so boundary merges during older-history pagination preserve
 * row identity, scroll anchor, and step fold state without recreating visible composables.
 */
@Immutable
sealed interface StageDisplayRow {
    val stableKey: String
    val contentType: StageRowContentType
    val topSpacingDp: Dp
    val isTurnActive: Boolean

    @Immutable
    data class Prompt(
        override val stableKey: String,
        override val topSpacingDp: Dp,
        override val isTurnActive: Boolean,
        val prompt: FfiTimelineItem.UserPrompt,
        val anchorSeq: ULong,
        val showRewindAction: Boolean,
        val turnIndex: UInt = 0u,
    ) : StageDisplayRow {
        override val contentType: StageRowContentType = StageRowContentType.PROMPT
    }

    @Immutable
    data class StepGroup(
        override val stableKey: String,
        override val topSpacingDp: Dp,
        override val isTurnActive: Boolean,
        val disclosureMode: StepDisclosureMode,
        val items: List<FfiTimelineItem>,
        val foldHint: FfiTurnFoldHint?,
        val isActive: Boolean,
        val isTrailingLatest: Boolean = false,
        val autoOpenForError: Boolean,
        val unrecoveredFailureCount: Int,
        val workSummaryLabel: String,
        val workSummaryLiveLabel: String,
        val workSummaryIncludesFailure: Boolean,
        val workDurationMs: Long,
        val thoughtDurationMs: Long,
        val startedAtMs: Long,
    ) : StageDisplayRow {
        override val contentType: StageRowContentType = StageRowContentType.STEP_GROUP
    }

    @Immutable
    data class Thinking(
        override val stableKey: String,
        override val topSpacingDp: Dp,
        override val isTurnActive: Boolean,
        val item: FfiTimelineItem.AssistantThinking,
        val isActive: Boolean,
        val thoughtDurationMs: Long,
        val startedAtMs: Long,
    ) : StageDisplayRow {
        override val contentType: StageRowContentType = StageRowContentType.THINKING
    }

    @Immutable
    data class Tool(
        override val stableKey: String,
        override val topSpacingDp: Dp,
        override val isTurnActive: Boolean,
        val item: FfiTimelineItem.ToolCall,
        val autoExpandForError: Boolean,
    ) : StageDisplayRow {
        override val contentType: StageRowContentType = StageRowContentType.TOOL
    }

    @Immutable
    data class MarkdownBlock(
        override val stableKey: String,
        override val topSpacingDp: Dp,
        override val isTurnActive: Boolean,
        val block: FfiRichBlock?,
        val fallbackText: String,
        val blockVersion: Int,
        override val contentType: StageRowContentType,
    ) : StageDisplayRow

    @Immutable
    data class Diagram(
        override val stableKey: String,
        override val topSpacingDp: Dp,
        override val isTurnActive: Boolean,
        val kind: FfiDiagramKind,
        val block: FfiRichBlock.CodeBlock,
    ) : StageDisplayRow {
        override val contentType: StageRowContentType = StageRowContentType.DIAGRAM
    }

    @Immutable
    data class AgentMessage(
        override val stableKey: String,
        override val topSpacingDp: Dp,
        override val isTurnActive: Boolean,
        val message: FfiTimelineItem.AgentMessage,
    ) : StageDisplayRow {
        override val contentType: StageRowContentType = StageRowContentType.AGENT_MESSAGE
    }

    @Immutable
    data class ChangesBar(
        override val stableKey: String,
        override val topSpacingDp: Dp,
        override val isTurnActive: Boolean,
        val diffs: List<FfiTurnFileDiffSummary>,
    ) : StageDisplayRow {
        override val contentType: StageRowContentType = StageRowContentType.CHANGES_BAR
    }

    @Immutable
    data class TurnFooter(
        override val stableKey: String,
        override val topSpacingDp: Dp,
        override val isTurnActive: Boolean,
        val isLastTurn: Boolean,
        val replyText: String,
        val completedAtMs: Long,
        val forkUpToSeq: ULong?,
    ) : StageDisplayRow {
        override val contentType: StageRowContentType = StageRowContentType.TURN_FOOTER
    }

    @Immutable
    data class Wakeup(
        override val stableKey: String,
        override val topSpacingDp: Dp,
        override val isTurnActive: Boolean,
        val label: String,
    ) : StageDisplayRow {
        override val contentType: StageRowContentType = StageRowContentType.WAKEUP
    }

    @Immutable
    data class Compaction(
        override val stableKey: String,
        override val topSpacingDp: Dp,
        override val isTurnActive: Boolean,
        val label: String,
        val isLive: Boolean = false,
    ) : StageDisplayRow {
        override val contentType: StageRowContentType = StageRowContentType.COMPACTION
    }

    @Immutable
    data class Notice(
        override val stableKey: String,
        override val topSpacingDp: Dp,
        override val isTurnActive: Boolean,
        val notice: FfiTimelineItem.Notice,
    ) : StageDisplayRow {
        override val contentType: StageRowContentType = StageRowContentType.NOTICE
    }

    @Immutable
    data class Working(
        override val stableKey: String,
        override val topSpacingDp: Dp,
        override val isTurnActive: Boolean,
        val label: String,
    ) : StageDisplayRow {
        override val contentType: StageRowContentType = StageRowContentType.WORKING
    }
}

/**
 * Globally stable timeline-item key independent of synthetic `turn-init-*` keys.
 */
fun stableTimelineItemKey(item: FfiTimelineItem): String = when (item) {
    is FfiTimelineItem.UserPrompt -> {
        val id = item.messageId.trim()
        if (id.isNotEmpty()) "user:$id" else "user:seq-${item.seq}"
    }
    is FfiTimelineItem.AssistantThinking -> {
        val id = item.itemId.trim()
        if (id.isNotEmpty()) "think:$id" else "think:seq-${item.seq}"
    }
    is FfiTimelineItem.AssistantMessage -> {
        val id = item.itemId.trim()
        if (id.isNotEmpty()) "msg:$id" else "msg:seq-${item.seq}"
    }
    is FfiTimelineItem.ToolCall -> {
        val id = item.callId.trim()
        if (id.isNotEmpty()) "tool:$id" else "tool:seq-${item.seq}"
    }
    is FfiTimelineItem.PermissionRequest -> "perm:${item.requestId.ifBlank { "seq-${item.seq}" }}"
    is FfiTimelineItem.QuestionRequest -> "q:${item.requestId.ifBlank { "seq-${item.seq}" }}"
    is FfiTimelineItem.Notice -> "notice:${item.seq}:${item.message.hashCode()}"
    is FfiTimelineItem.AgentMessage -> {
        val id = item.messageId.trim()
        if (id.isNotEmpty()) "am:$id" else "am:seq-${item.seq}"
    }
}

private fun timelineItemSeq(item: FfiTimelineItem): ULong = when (item) {
    is FfiTimelineItem.UserPrompt -> item.seq
    is FfiTimelineItem.AssistantThinking -> item.seq
    is FfiTimelineItem.AssistantMessage -> item.seq
    is FfiTimelineItem.ToolCall -> item.seq
    is FfiTimelineItem.PermissionRequest -> item.seq
    is FfiTimelineItem.QuestionRequest -> item.seq
    is FfiTimelineItem.Notice -> item.seq
    is FfiTimelineItem.AgentMessage -> item.seq
}

private fun firstStepAnchorKey(items: List<FfiTimelineItem>, fallback: String): String {
    val first = items.firstOrNull() ?: return fallback
    return stableTimelineItemKey(first)
}

fun findTrailingUnrecoveredFailureStart(items: List<FfiTimelineItem>): Int? {
    var failureStart: Int? = null
    for (i in items.indices) {
        val tool = items[i] as? FfiTimelineItem.ToolCall ?: continue
        when (tool.status) {
            FfiToolStatus.FAILED, FfiToolStatus.DENIED -> {
                if (failureStart == null) failureStart = i
            }
            FfiToolStatus.COMPLETED -> {
                failureStart = null
            }
            else -> Unit
        }
    }
    return failureStart
}

fun countTrailingUnrecoveredFailures(items: List<FfiTimelineItem>): Int {
    val start = findTrailingUnrecoveredFailureStart(items) ?: return 0
    var count = 0
    for (i in start until items.size) {
        val tool = items[i] as? FfiTimelineItem.ToolCall ?: continue
        if (tool.status == FfiToolStatus.FAILED || tool.status == FfiToolStatus.DENIED) {
            count += 1
        }
    }
    return count
}

fun resolveStepFoldSlice(
    items: List<FfiTimelineItem>,
    foldHint: FfiTurnFoldHint?,
    earlierStepsRevealed: Boolean,
): StepFoldSlice {
    val threshold = foldHint?.threshold?.toInt()?.takeIf { it > 0 } ?: STAGE_LONG_STEP_LIST_THRESHOLD
    val recentVisible = foldHint?.recentVisible?.toInt()?.takeIf { it > 0 } ?: STAGE_RECENT_VISIBLE_STEP_COUNT
    val totalSteps = items.size
    val rawHidden = if (foldHint != null) {
        foldHint.hiddenCount.toInt().coerceIn(0, totalSteps)
    } else if (totalSteps > threshold) {
        (totalSteps - recentVisible).coerceAtLeast(0)
    } else {
        0
    }
    val isCollapsible = rawHidden > 0
    val hiddenCount = if (earlierStepsRevealed) 0 else rawHidden
    val startIndex = if (earlierStepsRevealed) 0 else rawHidden
    val trailingFailureStart = foldHint?.trailingFailureStart?.toInt()
        ?: findTrailingUnrecoveredFailureStart(items)
    return StepFoldSlice(
        totalSteps = totalSteps,
        threshold = threshold,
        recentVisible = recentVisible,
        hiddenCount = hiddenCount,
        startIndex = startIndex,
        isCollapsible = isCollapsible,
        trailingFailureStart = trailingFailureStart,
    )
}

fun shouldAutoExpandToolStep(
    originalIndex: Int,
    item: FfiTimelineItem,
    trailingFailureStart: Int?,
): Boolean {
    if (trailingFailureStart == null || originalIndex < trailingFailureStart) return false
    val tool = item as? FfiTimelineItem.ToolCall ?: return false
    return tool.status == FfiToolStatus.FAILED || tool.status == FfiToolStatus.DENIED
}

/**
 * Returns whether an outer step group is eligible for automatic expansion under
 * [FfiStepDisplayMode.EXPAND_ACTIVE]: only the latest trailing active step group.
 */
fun isStepGroupAutoExpandCandidate(
    stepDisplayMode: FfiStepDisplayMode,
    isActive: Boolean,
    isTrailingLatest: Boolean,
): Boolean = stepDisplayMode == FfiStepDisplayMode.EXPAND_ACTIVE && isActive && isTrailingLatest

/**
 * Computes whether an outer step group should hold its expanded state across the 300ms
 * auto-collapse debounce window.
 *
 * - Initial mount of a historical/settled group (`prevCandidate == false`, `wasHolding == false`)
 *   returns `false` immediately (`0ms`, zero flash).
 * - Transitions `prevCandidate: true -> false` while staying in [FfiStepDisplayMode.EXPAND_ACTIVE]
 *   with untouched `userExpandState == 0` and `!autoOpenForError` return `true` synchronously
 *   during composition (zero 1-frame flicker).
 * - Explicit user toggles (`userExpandState != 0`), `autoOpenForError`, re-entering active state,
 *   or changing [stepDisplayMode] in Settings immediately clear the hold (`false`, no 300ms delay).
 */
fun computeStepGroupAutoCollapseHold(
    prevCandidate: Boolean,
    prevMode: FfiStepDisplayMode,
    wasHolding: Boolean,
    isAutoExpandCandidate: Boolean,
    stepDisplayMode: FfiStepDisplayMode,
    userExpandState: Int,
    autoOpenForError: Boolean,
): Boolean {
    if (userExpandState != 0 ||
        autoOpenForError ||
        stepDisplayMode != FfiStepDisplayMode.EXPAND_ACTIVE ||
        isAutoExpandCandidate
    ) {
        return false
    }
    if (prevMode != FfiStepDisplayMode.EXPAND_ACTIVE) {
        return false
    }
    return prevCandidate || wasHolding
}

/**
 * Cross-platform tri-state step-group outer disclosure rule:
 * - Explicit user toggle (`userExpandState`: `1` = expanded, `-1` = collapsed, `0` = untouched)
 *   always wins.
 * - `ALWAYS_EXPANDED` opens the outer step group across all turns (inner details & earlier folded
 *   steps remain collapsed unless expanded manually or via settled trailing failure).
 * - `autoOpenForError` always opens settled groups with trailing unrecovered failures.
 * - `EXPAND_ACTIVE` opens only the latest trailing active step group (plus its 300ms collapse
 *   hold window once settled or followed by prose/another segment).
 * - `ALWAYS_COLLAPSED` keeps step groups collapsed unless a step failed.
 */
fun resolveStepGroupEffectiveExpanded(
    userExpandState: Int,
    autoOpenForError: Boolean,
    stepDisplayMode: FfiStepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
    isAutoExpandCandidate: Boolean = false,
    holdingAutoCollapse: Boolean = false,
): Boolean = when {
    userExpandState > 0 -> true
    userExpandState < 0 -> false
    stepDisplayMode == FfiStepDisplayMode.ALWAYS_EXPANDED -> true
    autoOpenForError -> true
    stepDisplayMode == FfiStepDisplayMode.EXPAND_ACTIVE -> isAutoExpandCandidate || holdingAutoCollapse
    else -> false
}

fun isThoughtOnlyStepGroup(items: List<FfiTimelineItem>): Boolean =
    items.isNotEmpty() && items.all { it is FfiTimelineItem.AssistantThinking }

fun formatElapsedDurationSec(totalSec: Long): String {
    val safe = totalSec.coerceAtLeast(0L)
    if (safe < 60L) return "${safe}s"
    if (safe < 3600L) {
        val mins = safe / 60L
        val rem = safe % 60L
        return if (rem > 0L) "${mins}m ${rem}s" else "${mins}m"
    }
    val hours = safe / 3600L
    val remMins = (safe % 3600L) / 60L
    return if (remMins > 0L) "${hours}h ${remMins}m" else "${hours}h"
}

fun resolveEffectiveWorkDurationMs(turn: FfiStageTurn): Long {
    turn.effectiveWorkDurationMs?.takeIf { it >= 1000L }?.let { return it }
    turn.workDurationMs?.takeIf { it >= 1000L }?.let { return it }
    turn.turnDurationMs?.takeIf { it >= 1000L }?.let { return it }
    val started = turn.startedAtMs ?: 0L
    val completed = turn.completedAtMs ?: 0L
    if (started > 0L && completed > started && (completed - started) >= 1000L) {
        return completed - started
    }
    val segs = effectiveDisplaySegments(turn)
    var segSum = 0L
    segs.forEach { seg ->
        if (seg is FfiTurnLiveSegment.StepGroup) {
            segSum += (seg.workDurationMs ?: 0L).coerceAtLeast(0L)
        }
    }
    return if (segSum >= 1000L) segSum else 0L
}

fun isHiddenWakeupLabel(label: String?): Boolean {
    val trimmed = label?.trim().orEmpty()
    if (trimmed.isEmpty()) return true
    val lower = trimmed.lowercase()
    return lower.startsWith("waiting for ") ||
        lower == "waiting for" ||
        lower.startsWith("resumed from background task") ||
        trimmed.startsWith("已从后台任务恢复") ||
        trimmed.startsWith("バックグラウンドタスクから再開")
}

fun effectiveDisplaySegments(turn: FfiStageTurn): List<FfiTurnLiveSegment> {
    return turn.displaySegments ?: turn.liveSegments
}

fun filterVisibleDisplaySegments(rawSegments: List<FfiTurnLiveSegment>): List<FfiTurnLiveSegment> {
    val out = ArrayList<FfiTurnLiveSegment>(rawSegments.size)
    for (seg in rawSegments) {
        if (seg is FfiTurnLiveSegment.Wakeup) {
            if (isHiddenWakeupLabel(seg.label)) continue
            val prev = out.lastOrNull() as? FfiTurnLiveSegment.Wakeup
            if (prev != null && prev.label.trim().equals(seg.label.trim(), ignoreCase = true)) {
                continue
            }
        }
        out.add(seg)
    }
    return out
}

fun isCompactionMarkerTurn(turn: FfiStageTurn): Boolean {
    if (!turn.isCompactionCommand) return false
    if (turn.foldedSteps.isNotEmpty() || turn.terminalReply != null || turn.lastAssistantReply != null) {
        return false
    }
    val segs = effectiveDisplaySegments(turn)
    return segs.none {
        it is FfiTurnLiveSegment.StepGroup || it is FfiTurnLiveSegment.AssistantMessage
    }
}

fun isTurnWorkedOnlyFoldableSettled(turn: FfiStageTurn, isTurnActive: Boolean): Boolean {
    if (isTurnActive) return false
    turn.foldHint?.let { return it.isWorkedOnlyFoldable }
    val segs = filterVisibleDisplaySegments(effectiveDisplaySegments(turn))
    if (segs.size < 2) return false
    val lastSeg = segs.last() as? FfiTurnLiveSegment.AssistantMessage ?: return false
    val lastMsg = lastSeg.item as? FfiTimelineItem.AssistantMessage ?: return false
    if (lastMsg.text.isBlank() && lastMsg.blocks.isEmpty()) return false
    var totalActions = 0u
    for (i in 0 until segs.lastIndex) {
        val group = segs[i] as? FfiTurnLiveSegment.StepGroup ?: return false
        totalActions += group.summary.counts.actionSteps
    }
    return totalActions > 0u
}

fun resolveTurnForkUpToSeq(turn: FfiStageTurn): ULong? {
    turn.forkUpToSeq?.takeIf { it > 0uL }?.let { return it }
    var maxSeq = 0uL
    fun record(seq: ULong?) {
        if (seq != null && seq > maxSeq) maxSeq = seq
    }
    record(turn.anchorSeq)
    turn.userPrompt?.let { record(timelineItemSeq(it)) }
    turn.agentMessage?.let { record(timelineItemSeq(it)) }
    turn.terminalReply?.let { record(timelineItemSeq(it)) }
    turn.lastAssistantReply?.let { record(timelineItemSeq(it)) }
    turn.foldedSteps.forEach { record(timelineItemSeq(it)) }
    turn.notices.forEach { record(timelineItemSeq(it)) }
    turn.compactions.forEach { record(it.seq) }
    fun scan(segs: List<FfiTurnLiveSegment>) {
        segs.forEach { seg ->
            when (seg) {
                is FfiTurnLiveSegment.StepGroup -> seg.items.forEach { record(timelineItemSeq(it)) }
                is FfiTurnLiveSegment.AssistantMessage -> record(timelineItemSeq(seg.item))
                is FfiTurnLiveSegment.AgentMessage -> record(timelineItemSeq(seg.item))
                is FfiTurnLiveSegment.Notice -> record(timelineItemSeq(seg.item))
                is FfiTurnLiveSegment.Compaction,
                is FfiTurnLiveSegment.Wakeup -> Unit
            }
        }
    }
    scan(turn.liveSegments)
    turn.displaySegments?.let(::scan)
    return maxSeq.takeIf { it > 0uL }
}

internal fun isLiveCompactionSegment(key: String, label: String): Boolean {
    if (key.startsWith("compact-live-")) return true
    val lower = label.lowercase()
    return lower.contains("compacting") || lower.contains("compaction requested")
}

internal fun isAgentMessageDelegatedBubble(msg: FfiTimelineItem.AgentMessage): Boolean =
    msg.visibility == FfiAgentMessageVisibility.DIRECT_PROMPT_BUBBLE ||
        (msg.visibility != FfiAgentMessageVisibility.HIDDEN &&
            msg.kind == FfiAgentMessageKind.DIRECT_MESSAGE &&
            msg.permissionContext == null &&
            !(msg.displaySourceTitle ?: msg.sourceTitle).isNullOrBlank())

fun hasVisibleTurnBody(turn: FfiStageTurn): Boolean {
    if (turn.hasVisibleBody) return true
    if (isCompactionMarkerTurn(turn)) return false
    val segs = effectiveDisplaySegments(turn)
    if (segs.isNotEmpty()) {
        return segs.any { seg ->
            when (seg) {
                is FfiTurnLiveSegment.Wakeup -> !isHiddenWakeupLabel(seg.label)
                is FfiTurnLiveSegment.AgentMessage -> {
                    val am = seg.item as? FfiTimelineItem.AgentMessage ?: return@any false
                    am.visibility != FfiAgentMessageVisibility.HIDDEN &&
                        am.kind != FfiAgentMessageKind.HEARTBEAT &&
                        !isAgentMessageDelegatedBubble(am)
                }
                else -> true
            }
        }
    }
    return turn.foldedSteps.isNotEmpty() ||
        turn.terminalReply != null ||
        turn.lastAssistantReply != null ||
        turn.notices.isNotEmpty()
}

fun resolveTurnFooterReplyText(turn: FfiStageTurn): String {
    turn.footerReplyText?.trim()?.takeIf { it.isNotEmpty() }?.let { return it }
    (turn.lastAssistantReply as? FfiTimelineItem.AssistantMessage)?.let { reply ->
        val txt = extractAssistantReplyPlainText(reply)
        if (txt.isNotEmpty()) return txt
    }
    (turn.terminalReply as? FfiTimelineItem.AssistantMessage)?.let { reply ->
        val txt = extractAssistantReplyPlainText(reply)
        if (txt.isNotEmpty()) return txt
    }
    val segs = effectiveDisplaySegments(turn)
    for (i in segs.lastIndex downTo 0) {
        val msg = (segs[i] as? FfiTurnLiveSegment.AssistantMessage)?.item as? FfiTimelineItem.AssistantMessage
        if (msg != null) {
            val txt = extractAssistantReplyPlainText(msg)
            if (txt.isNotEmpty()) return txt
        }
    }
    return ""
}

internal fun extractAssistantReplyPlainText(reply: FfiTimelineItem.AssistantMessage): String {
    if (reply.text.isNotBlank()) return reply.text.trim()
    return buildString {
        reply.blocks.forEach { block ->
            when (block) {
                is FfiRichBlock.Heading -> appendLine(block.spans.joinToString("") { it.text })
                is FfiRichBlock.Paragraph -> appendLine(block.spans.joinToString("") { it.text })
                is FfiRichBlock.ListItem -> appendLine("• " + block.spans.joinToString("") { it.text })
                is FfiRichBlock.BlockQuote -> appendLine("> " + block.spans.joinToString("") { it.text })
                is FfiRichBlock.CodeBlock -> {
                    appendLine("```${block.language}")
                    appendLine(block.rawCode)
                    appendLine("```")
                }
                is FfiRichBlock.Table -> {
                    if (block.headers.isNotEmpty()) {
                        appendLine(block.headers.joinToString(" | ") { cell -> cell.spans.joinToString("") { it.text } })
                    }
                    block.rows.forEach { row ->
                        appendLine(row.cells.joinToString(" | ") { cell -> cell.spans.joinToString("") { it.text } })
                    }
                }
                is FfiRichBlock.MathBlock -> {
                    appendLine("$$")
                    appendLine(block.tex)
                    appendLine("$$")
                }
                is FfiRichBlock.Media -> {
                    val label = block.alt.trim()
                    appendLine(if (label.isNotEmpty()) "$label (${block.url})" else block.url)
                }
                FfiRichBlock.HorizontalRule -> appendLine("---")
            }
        }
    }.trim()
}

private fun hasStreamingAssistantReply(turn: FfiStageTurn): Boolean {
    if ((turn.terminalReply as? FfiTimelineItem.AssistantMessage)?.streaming == true) return true
    if ((turn.lastAssistantReply as? FfiTimelineItem.AssistantMessage)?.streaming == true) return true
    val segs = effectiveDisplaySegments(turn)
    for (i in segs.lastIndex downTo 0) {
        val msg = (segs[i] as? FfiTurnLiveSegment.AssistantMessage)?.item as? FfiTimelineItem.AssistantMessage
        if (msg?.streaming == true) return true
    }
    return false
}

/**
 * Authoritative active-turn key resolution (`StageFoldLogic.ets`) preventing footer/changes-bar
 * flicker in gaps between tool calls and intermediate assistant replies.
 */
fun resolveActiveTurnKey(
    turns: List<FfiStageTurn>,
    activeAgent: FfiAgentCard?,
    hasPendingPermissions: Boolean,
    hasPendingQuestions: Boolean,
    serverActiveTurnKey: String? = null,
): String? {
    val lastTurn = turns.lastOrNull() ?: return null
    if (!serverActiveTurnKey.isNullOrBlank() && turns.any { it.key == serverActiveTurnKey }) {
        return serverActiveTurnKey
    }
    val lastStreaming = hasStreamingAssistantReply(lastTurn)
    if (activeAgent != null) {
        val foregroundRunning = activeAgent.isForegroundRunning()
        val awaitingGate = activeAgent.isAwaitingPermission || hasPendingPermissions || hasPendingQuestions
        val initializing = activeAgent.statusLabel.contains("initializ", ignoreCase = true)
        if (foregroundRunning || awaitingGate || initializing) {
            return lastTurn.key
        }
        val statusLower = activeAgent.statusLabel.lowercase()
        val closedOrError = statusLower.contains("closed") || statusLower.contains("error")
        if (!activeAgent.hasBackgroundTasks && !closedOrError && lastStreaming) {
            return lastTurn.key
        }
        return null
    }
    return if (lastTurn.hasActiveItem || lastStreaming) lastTurn.key else null
}

private const val LEGACY_DIAGRAM_CACHE_MAX_ENTRIES = 128
private const val LEGACY_DIAGRAM_CACHE_MAX_CODE_CHARS = 131_072
private const val SETTLED_TURN_CACHE_MAX_ENTRIES = 256

private data class LegacyDiagramCacheKey(
    val language: String,
    val rawCode: String,
)

private val legacyDiagramCacheLock = Any()
private val legacyDiagramCache = LinkedHashMap<LegacyDiagramCacheKey, FfiDiagramKind?>(64, 0.75f, true)

private fun <K, V> trimLruCacheIfNeeded(cache: LinkedHashMap<K, V>, maxEntries: Int) {
    if (cache.size <= maxEntries) return
    val iter = cache.entries.iterator()
    while (cache.size > maxEntries && iter.hasNext()) {
        iter.next()
        iter.remove()
    }
}

/**
 * Resolves the diagram kind of a fenced [FfiRichBlock.CodeBlock] without per-tick JNA crossings:
 * trusts Rust Core's precomputed `diagramKind` / `contentHash` first, maps canonical diagram
 * fence languages directly, and memoizes legacy `xml`/`html` blocks lacking `contentHash`.
 */
internal fun resolveStageCodeBlockDiagramKind(block: FfiRichBlock.CodeBlock): FfiDiagramKind? {
    when (block.diagramKind?.trim()?.lowercase(Locale.ROOT)) {
        "mermaid" -> return FfiDiagramKind.MERMAID
        "svg" -> return FfiDiagramKind.SVG
        "graphviz", "dot" -> return FfiDiagramKind.GRAPHVIZ
    }
    if (block.contentHash.isNotEmpty()) return null
    val lang = block.language.trim().lowercase(Locale.ROOT)
    return when (lang) {
        "mermaid", "mmd" -> FfiDiagramKind.MERMAID
        "svg" -> FfiDiagramKind.SVG
        "dot", "graphviz" -> FfiDiagramKind.GRAPHVIZ
        "xml", "html" -> {
            val raw = block.rawCode
            if (raw.length > LEGACY_DIAGRAM_CACHE_MAX_CODE_CHARS) {
                detectDiagramKind(block.language, raw)
            } else {
                val key = LegacyDiagramCacheKey(lang, raw)
                synchronized(legacyDiagramCacheLock) {
                    if (legacyDiagramCache.containsKey(key)) {
                        return legacyDiagramCache[key]
                    }
                }
                val detected = detectDiagramKind(block.language, raw)
                synchronized(legacyDiagramCacheLock) {
                    legacyDiagramCache[key] = detected
                    trimLruCacheIfNeeded(legacyDiagramCache, LEGACY_DIAGRAM_CACHE_MAX_ENTRIES)
                }
                detected
            }
        }
        else -> null
    }
}

private class SettledTurnIdentityKey(
    turn: FfiStageTurn,
    val isFirstTurn: Boolean,
    val isLastTurn: Boolean,
    val isAgentBusy: Boolean,
) {
    val ref: WeakReference<FfiStageTurn> = WeakReference(turn)
    private val cachedHash: Int = run {
        var h = System.identityHashCode(turn)
        h = 31 * h + if (isFirstTurn) 1 else 0
        h = 31 * h + if (isLastTurn) 1 else 0
        h = 31 * h + if (isAgentBusy) 1 else 0
        h
    }

    override fun hashCode(): Int = cachedHash

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is SettledTurnIdentityKey) return false
        if (cachedHash != other.cachedHash ||
            isFirstTurn != other.isFirstTurn ||
            isLastTurn != other.isLastTurn ||
            isAgentBusy != other.isAgentBusy
        ) {
            return false
        }
        val selfTurn = ref.get() ?: return false
        return selfTurn === other.ref.get()
    }
}

private val settledTurnCacheLock = Any()
private val settledTurnCache = LinkedHashMap<SettledTurnIdentityKey, List<StageDisplayRow>>(64, 0.75f, true)

internal fun computeBlockVersionHash(block: FfiRichBlock): Int = when (block) {
    is FfiRichBlock.CodeBlock ->
        if (block.contentHash.isNotEmpty()) block.contentHash.hashCode() else block.hashCode()
    is FfiRichBlock.MathBlock ->
        if (block.contentHash.isNotEmpty()) block.contentHash.hashCode() else block.hashCode()
    is FfiRichBlock.Media ->
        if (block.contentHash.isNotEmpty()) block.contentHash.hashCode() else block.hashCode()
    else -> block.hashCode()
}

private fun classifyMarkdownContentType(block: FfiRichBlock): StageRowContentType = when (block) {
    is FfiRichBlock.CodeBlock -> StageRowContentType.MARKDOWN_CODE
    is FfiRichBlock.Table -> StageRowContentType.MARKDOWN_TABLE
    is FfiRichBlock.MathBlock -> StageRowContentType.MARKDOWN_MATH
    is FfiRichBlock.Media -> StageRowContentType.MARKDOWN_MEDIA
    FfiRichBlock.HorizontalRule -> StageRowContentType.MARKDOWN_DIVIDER
    is FfiRichBlock.Heading,
    is FfiRichBlock.Paragraph,
    is FfiRichBlock.ListItem,
    is FfiRichBlock.BlockQuote -> StageRowContentType.MARKDOWN_PROSE
}

private fun blockKindKeyTag(block: FfiRichBlock): String = when (block) {
    is FfiRichBlock.Heading -> "h${block.level}"
    is FfiRichBlock.Paragraph -> "p"
    is FfiRichBlock.CodeBlock -> "code"
    is FfiRichBlock.ListItem -> if (block.checked != null) "task" else "li"
    is FfiRichBlock.BlockQuote -> "bq"
    is FfiRichBlock.Table -> "tbl"
    is FfiRichBlock.MathBlock -> "math"
    is FfiRichBlock.Media -> "media"
    FfiRichBlock.HorizontalRule -> "hr"
}

private fun resolveInterBlockGapDp(blocks: List<FfiRichBlock>, idx: Int): Dp {
    if (idx <= 0 || idx >= blocks.size) return 0.dp
    val blk = blocks[idx]
    val prev = blocks[idx - 1]
    return when (blk) {
        is FfiRichBlock.Heading -> if (blk.level <= 2u) OrbitSpacing.lg else OrbitSpacing.md
        is FfiRichBlock.ListItem -> if (prev is FfiRichBlock.ListItem) 5.dp else OrbitSpacing.sm
        is FfiRichBlock.Paragraph -> if (prev is FfiRichBlock.Heading) OrbitSpacing.sm else 10.dp
        else -> 10.dp
    }
}

private fun isSegmentGroupActive(
    visibleSegs: List<FfiTurnLiveSegment>,
    seg: FfiTurnLiveSegment.StepGroup,
    segIdx: Int,
    isTurnActive: Boolean,
): Boolean {
    if (!isTurnActive || seg.hasFollowingContent) return false
    val isLastSeg = segIdx == visibleSegs.lastIndex
    val isTrailingFailed = !seg.hasRunningStep && seg.summary.counts.unrecoveredFailureCount > 0u
    return seg.hasRunningStep || (isLastSeg && !isTrailingFailed)
}

private fun resolveCombinedWorkedSteps(turn: FfiStageTurn): List<FfiTimelineItem> {
    if (turn.foldedSteps.isNotEmpty()) return turn.foldedSteps
    val segs = effectiveDisplaySegments(turn)
    val out = ArrayList<FfiTimelineItem>()
    for (i in 0 until (segs.size - 1).coerceAtLeast(0)) {
        val group = segs[i] as? FfiTurnLiveSegment.StepGroup ?: continue
        out.addAll(group.items)
    }
    return out
}

private fun resolveWorkedFinalReply(turn: FfiStageTurn): FfiTimelineItem.AssistantMessage? {
    (turn.terminalReply as? FfiTimelineItem.AssistantMessage)?.let { return it }
    val segs = effectiveDisplaySegments(turn)
    for (i in segs.lastIndex downTo 0) {
        val msg = (segs[i] as? FfiTurnLiveSegment.AssistantMessage)?.item as? FfiTimelineItem.AssistantMessage
        if (msg != null) return msg
    }
    return null
}

private fun appendAssistantMessageRows(
    out: MutableList<StageDisplayRow>,
    item: FfiTimelineItem.AssistantMessage,
    firstRowTopGap: Dp,
    isTurnActive: Boolean,
) {
    val itemKey = stableTimelineItemKey(item)
    val blocks = item.blocks
    if (blocks.isNotEmpty()) {
        blocks.forEachIndexed { bIdx, blk ->
            val topGap = if (bIdx == 0) firstRowTopGap else resolveInterBlockGapDp(blocks, bIdx)
            if (blk is FfiRichBlock.CodeBlock) {
                val diagKind = resolveStageCodeBlockDiagramKind(blk)
                if (diagKind != null) {
                    out.add(
                        StageDisplayRow.Diagram(
                            stableKey = "diag:$itemKey:b$bIdx:${diagKind.name}",
                            topSpacingDp = topGap,
                            isTurnActive = isTurnActive,
                            kind = diagKind,
                            block = blk,
                        )
                    )
                    return@forEachIndexed
                }
            }
            out.add(
                StageDisplayRow.MarkdownBlock(
                    stableKey = "$itemKey:b$bIdx:${blockKindKeyTag(blk)}",
                    topSpacingDp = topGap,
                    isTurnActive = isTurnActive,
                    block = blk,
                    fallbackText = "",
                    blockVersion = computeBlockVersionHash(blk),
                    contentType = classifyMarkdownContentType(blk),
                )
            )
        }
        return
    }
    val fallback = item.text.trim()
    if (fallback.isNotEmpty()) {
        out.add(
            StageDisplayRow.MarkdownBlock(
                stableKey = "$itemKey:fallback",
                topSpacingDp = firstRowTopGap,
                isTurnActive = isTurnActive,
                block = null,
                fallbackText = item.text,
                blockVersion = item.text.hashCode(),
                contentType = StageRowContentType.MARKDOWN_PROSE,
            )
        )
    }
}

private fun appendStepOrThinkingRow(
    out: MutableList<StageDisplayRow>,
    items: List<FfiTimelineItem>,
    disclosureMode: StepDisclosureMode,
    foldHint: FfiTurnFoldHint?,
    isActive: Boolean,
    isTrailingLatest: Boolean,
    autoOpenForError: Boolean,
    unrecoveredFailureCount: Int,
    workSummaryLabel: String,
    workSummaryLiveLabel: String,
    workSummaryIncludesFailure: Boolean,
    workDurationMs: Long,
    thoughtDurationMs: Long,
    startedAtMs: Long,
    topGap: Dp,
    isTurnActive: Boolean,
) {
    if (items.isEmpty()) return
    // Single-thought fast path: 1-tap direct expand with zero redundant outer container (`H-17`).
    if (items.size == 1 && items.first() is FfiTimelineItem.AssistantThinking) {
        val think = items.first() as FfiTimelineItem.AssistantThinking
        out.add(
            StageDisplayRow.Thinking(
                stableKey = stableTimelineItemKey(think),
                topSpacingDp = topGap,
                isTurnActive = isTurnActive,
                item = think,
                isActive = isActive,
                thoughtDurationMs = thoughtDurationMs,
                startedAtMs = startedAtMs,
            )
        )
        return
    }
    val anchor = firstStepAnchorKey(items, fallback = "steps-${items.size}")
    val modeTag = if (disclosureMode == StepDisclosureMode.WORKED) "w" else "a"
    out.add(
        StageDisplayRow.StepGroup(
            stableKey = "stepgrp:$anchor:$modeTag",
            topSpacingDp = topGap,
            isTurnActive = isTurnActive,
            disclosureMode = disclosureMode,
            items = items,
            foldHint = foldHint,
            isActive = isActive,
            isTrailingLatest = isTrailingLatest,
            autoOpenForError = autoOpenForError,
            unrecoveredFailureCount = unrecoveredFailureCount,
            workSummaryLabel = workSummaryLabel,
            workSummaryLiveLabel = workSummaryLiveLabel,
            workSummaryIncludesFailure = workSummaryIncludesFailure,
            workDurationMs = workDurationMs,
            thoughtDurationMs = thoughtDurationMs,
            startedAtMs = startedAtMs,
        )
    )
}

private fun appendSingleTurnRows(
    out: MutableList<StageDisplayRow>,
    turn: FfiStageTurn,
    isFirstTurn: Boolean,
    isLastTurn: Boolean,
    isTurnActive: Boolean,
    isAgentBusy: Boolean,
) {
    val turnStartGap = if (isFirstTurn) OrbitSpacing.sm else OrbitSpacing.xl

    var hasEmittedInTurn = false
    var justEmittedPrompt = false
    val turnRowsStart = out.size

    fun nextTopGap(): Dp = when {
        !hasEmittedInTurn -> turnStartGap
        justEmittedPrompt -> OrbitSpacing.md
        else -> OrbitSpacing.sm
    }

    fun pushRow(row: StageDisplayRow, isPrompt: Boolean = false) {
        out.add(row)
        hasEmittedInTurn = true
        justEmittedPrompt = isPrompt
    }

    val userPrompt = turn.userPrompt as? FfiTimelineItem.UserPrompt
    val isCompactionOnly = turn.isCompactionCommand ||
        (userPrompt != null && isBareCompactionPrompt(userPrompt))

    // 1. Opener: UserPrompt, Compaction-only marker, or AgentMessage
    if (isCompactionOnly) {
        pushRow(
            StageDisplayRow.Compaction(
                stableKey = "comp-turn:${userPrompt?.seq ?: turn.anchorSeq}",
                topSpacingDp = nextTopGap(),
                isTurnActive = isTurnActive,
                label = "",
                isLive = isTurnActive && turn.compactions.isEmpty(),
            )
        )
    } else if (userPrompt != null) {
        pushRow(
            StageDisplayRow.Prompt(
                stableKey = stableTimelineItemKey(userPrompt),
                topSpacingDp = nextTopGap(),
                isTurnActive = isTurnActive,
                prompt = userPrompt,
                anchorSeq = if (userPrompt.seq > 0uL) userPrompt.seq else turn.anchorSeq,
                showRewindAction = !isAgentBusy && (userPrompt.seq > 0uL || turn.anchorSeq > 0uL),
                turnIndex = turn.turnIndex,
            ),
            isPrompt = true,
        )
    } else {
        val am = turn.agentMessage as? FfiTimelineItem.AgentMessage
        if (am != null &&
            am.visibility != FfiAgentMessageVisibility.HIDDEN &&
            am.kind != FfiAgentMessageKind.HEARTBEAT
        ) {
            pushRow(
                StageDisplayRow.AgentMessage(
                    stableKey = stableTimelineItemKey(am),
                    topSpacingDp = nextTopGap(),
                    isTurnActive = isTurnActive,
                    message = am,
                ),
                isPrompt = isAgentMessageDelegatedBubble(am),
            )
        }
    }

    val effectiveWorkMs = resolveEffectiveWorkDurationMs(turn)
    val rawSegments = effectiveDisplaySegments(turn)

    // 2. Turn Body: displaySegments (authoritative) or legacy fallback
    if (rawSegments.isNotEmpty() || isTurnActive) {
        val workedFoldable = isTurnWorkedOnlyFoldableSettled(turn, isTurnActive)
        val combinedWorked = if (workedFoldable) resolveCombinedWorkedSteps(turn) else emptyList()
        val workedReply = if (workedFoldable) resolveWorkedFinalReply(turn) else null

        if (workedFoldable && combinedWorked.isNotEmpty() && workedReply != null) {
            val failCount = countTrailingUnrecoveredFailures(combinedWorked)
            val beforeSteps = out.size
            appendStepOrThinkingRow(
                out = out,
                items = combinedWorked,
                disclosureMode = StepDisclosureMode.WORKED,
                foldHint = turn.foldHint,
                isActive = false,
                isTrailingLatest = false,
                autoOpenForError = turn.hasUnrecoveredError && failCount > 0,
                unrecoveredFailureCount = failCount,
                workSummaryLabel = turn.workSummaryLabel,
                workSummaryLiveLabel = turn.workSummaryLiveLabel,
                workSummaryIncludesFailure = turn.workSummaryIncludesFailure,
                workDurationMs = effectiveWorkMs,
                thoughtDurationMs = turn.thoughtDurationMs ?: 0L,
                startedAtMs = turn.startedAtMs ?: 0L,
                topGap = nextTopGap(),
                isTurnActive = isTurnActive,
            )
            if (out.size > beforeSteps) {
                hasEmittedInTurn = true
                justEmittedPrompt = false
            }

            val beforeReply = out.size
            appendAssistantMessageRows(
                out = out,
                item = workedReply,
                firstRowTopGap = nextTopGap(),
                isTurnActive = isTurnActive,
            )
            if (out.size > beforeReply) {
                hasEmittedInTurn = true
                justEmittedPrompt = false
            }
        } else {
            val visibleSegs = filterVisibleDisplaySegments(rawSegments)
            visibleSegs.forEachIndexed { segIdx, seg ->
                when (seg) {
                    is FfiTurnLiveSegment.StepGroup -> {
                        val active = isSegmentGroupActive(visibleSegs, seg, segIdx, isTurnActive)
                        val trailingLatest = isLastTurn &&
                            segIdx == visibleSegs.lastIndex &&
                            !seg.hasFollowingContent
                        val failCount = if (seg.summary.counts.unrecoveredFailureCount > 0u) {
                            seg.summary.counts.unrecoveredFailureCount.toInt()
                        } else {
                            countTrailingUnrecoveredFailures(seg.items)
                        }
                        val beforeSteps = out.size
                        appendStepOrThinkingRow(
                            out = out,
                            items = seg.items,
                            disclosureMode = StepDisclosureMode.ACTIVITY,
                            foldHint = seg.foldHint ?: if (segIdx == visibleSegs.lastIndex) turn.foldHint else null,
                            isActive = active,
                            isTrailingLatest = trailingLatest,
                            autoOpenForError = !active && !seg.hasFollowingContent && failCount > 0,
                            unrecoveredFailureCount = failCount,
                            workSummaryLabel = seg.summary.label.ifBlank { turn.workSummaryLabel },
                            workSummaryLiveLabel = seg.summary.liveLabel.ifBlank { turn.workSummaryLiveLabel },
                            workSummaryIncludesFailure = seg.summary.labelIncludesFailure || turn.workSummaryIncludesFailure,
                            workDurationMs = seg.workDurationMs?.takeIf { it > 0L } ?: effectiveWorkMs,
                            thoughtDurationMs = seg.thoughtDurationMs ?: turn.thoughtDurationMs ?: 0L,
                            startedAtMs = seg.startedAtMs
                                ?: (if (active) turn.trailingActivityStartedAtMs else null)
                                ?: turn.startedAtMs
                                ?: 0L,
                            topGap = nextTopGap(),
                            isTurnActive = isTurnActive,
                        )
                        if (out.size > beforeSteps) {
                            hasEmittedInTurn = true
                            justEmittedPrompt = false
                        }
                    }

                    is FfiTurnLiveSegment.AssistantMessage -> {
                        val msg = seg.item as? FfiTimelineItem.AssistantMessage
                        if (msg != null) {
                            val beforeReply = out.size
                            appendAssistantMessageRows(
                                out = out,
                                item = msg,
                                firstRowTopGap = nextTopGap(),
                                isTurnActive = isTurnActive,
                            )
                            if (out.size > beforeReply) {
                                hasEmittedInTurn = true
                                justEmittedPrompt = false
                            }
                        }
                    }

                    is FfiTurnLiveSegment.AgentMessage -> {
                        val am = seg.item as? FfiTimelineItem.AgentMessage
                        if (am != null &&
                            am.visibility != FfiAgentMessageVisibility.HIDDEN &&
                            am.kind != FfiAgentMessageKind.HEARTBEAT
                        ) {
                            pushRow(
                                StageDisplayRow.AgentMessage(
                                    stableKey = stableTimelineItemKey(am),
                                    topSpacingDp = nextTopGap(),
                                    isTurnActive = isTurnActive,
                                    message = am,
                                ),
                                isPrompt = isAgentMessageDelegatedBubble(am),
                            )
                        }
                    }

                    is FfiTurnLiveSegment.Notice -> {
                        val notice = seg.item as? FfiTimelineItem.Notice
                        if (notice != null) {
                            pushRow(
                                StageDisplayRow.Notice(
                                    stableKey = stableTimelineItemKey(notice),
                                    topSpacingDp = nextTopGap(),
                                    isTurnActive = isTurnActive,
                                    notice = notice,
                                )
                            )
                        }
                    }

                    is FfiTurnLiveSegment.Compaction -> {
                        val live = isLiveCompactionSegment(seg.key, seg.label)
                        if (!live || isTurnActive) {
                            pushRow(
                                StageDisplayRow.Compaction(
                                    stableKey = "comp:${seg.key}",
                                    topSpacingDp = nextTopGap(),
                                    isTurnActive = isTurnActive,
                                    label = seg.label,
                                    isLive = live && isTurnActive,
                                )
                            )
                        }
                    }

                    is FfiTurnLiveSegment.Wakeup -> {
                        pushRow(
                            StageDisplayRow.Wakeup(
                                stableKey = "wakeup:${seg.key}",
                                topSpacingDp = nextTopGap(),
                                isTurnActive = isTurnActive,
                                label = seg.label,
                            )
                        )
                    }
                }
            }

            if (visibleSegs.isEmpty() && isTurnActive) {
                val anchor = if (out.size > turnRowsStart) {
                    out.last().stableKey
                } else {
                    "seq-${turn.anchorSeq}"
                }
                pushRow(
                    StageDisplayRow.Working(
                        stableKey = "working:$anchor",
                        topSpacingDp = nextTopGap(),
                        isTurnActive = true,
                        label = turn.workSummaryLiveLabel,
                    )
                )
            }
        }
    } else {
        // Legacy fallback body when displaySegments & liveSegments are absent
        if (turn.foldedSteps.isNotEmpty()) {
            val failCount = countTrailingUnrecoveredFailures(turn.foldedSteps)
            val hasFollowingLegacyContent = turn.compactions.isNotEmpty() ||
                ((turn.terminalReply as? FfiTimelineItem.AssistantMessage)?.let {
                    it.text.isNotBlank() || it.blocks.isNotEmpty()
                } == true) ||
                turn.notices.any { it is FfiTimelineItem.Notice }
            val beforeSteps = out.size
            appendStepOrThinkingRow(
                out = out,
                items = turn.foldedSteps,
                disclosureMode = if (isTurnWorkedOnlyFoldableSettled(turn, false)) {
                    StepDisclosureMode.WORKED
                } else {
                    StepDisclosureMode.ACTIVITY
                },
                foldHint = turn.foldHint,
                isActive = false,
                isTrailingLatest = isLastTurn && !hasFollowingLegacyContent,
                autoOpenForError = turn.hasUnrecoveredError && failCount > 0,
                unrecoveredFailureCount = failCount,
                workSummaryLabel = turn.workSummaryLabel,
                workSummaryLiveLabel = turn.workSummaryLiveLabel,
                workSummaryIncludesFailure = turn.workSummaryIncludesFailure,
                workDurationMs = effectiveWorkMs,
                thoughtDurationMs = turn.thoughtDurationMs ?: 0L,
                startedAtMs = turn.startedAtMs ?: 0L,
                topGap = nextTopGap(),
                isTurnActive = isTurnActive,
            )
            if (out.size > beforeSteps) {
                hasEmittedInTurn = true
                justEmittedPrompt = false
            }
        }

        turn.compactions.forEach { comp ->
            pushRow(
                StageDisplayRow.Compaction(
                    stableKey = "comp:seq-${comp.seq}:${comp.label.hashCode()}",
                    topSpacingDp = nextTopGap(),
                    isTurnActive = isTurnActive,
                    label = comp.label,
                )
            )
        }

        (turn.terminalReply as? FfiTimelineItem.AssistantMessage)?.let { reply ->
            val beforeReply = out.size
            appendAssistantMessageRows(
                out = out,
                item = reply,
                firstRowTopGap = nextTopGap(),
                isTurnActive = isTurnActive,
            )
            if (out.size > beforeReply) {
                hasEmittedInTurn = true
                justEmittedPrompt = false
            }
        }

        turn.notices.filterIsInstance<FfiTimelineItem.Notice>().forEach { notice ->
            pushRow(
                StageDisplayRow.Notice(
                    stableKey = stableTimelineItemKey(notice),
                    topSpacingDp = nextTopGap(),
                    isTurnActive = isTurnActive,
                    notice = notice,
                )
            )
        }
    }

    // 3. Settled Turn Changes Bar & Restrained Turn Footer anchored to last content row
    val lastContentKey = if (out.size > turnRowsStart) {
        out.last().stableKey
    } else {
        "anchor-${turn.anchorSeq}"
    }

    if (!isTurnActive && turn.turnDiffs.isNotEmpty()) {
        pushRow(
            StageDisplayRow.ChangesBar(
                stableKey = "changes:$lastContentKey",
                topSpacingDp = nextTopGap(),
                isTurnActive = false,
                diffs = turn.turnDiffs,
            )
        )
    }

    if (!isTurnActive && !isCompactionOnly && hasVisibleTurnBody(turn)) {
        val replyText = resolveTurnFooterReplyText(turn)
        val completedAtMs = turn.completedAtMs ?: 0L
        val forkUpToSeq = resolveTurnForkUpToSeq(turn)
        if (replyText.isNotEmpty() || completedAtMs > 0L) {
            pushRow(
                StageDisplayRow.TurnFooter(
                    stableKey = "footer:$lastContentKey",
                    topSpacingDp = OrbitSpacing.xs,
                    isTurnActive = false,
                    isLastTurn = isLastTurn,
                    replyText = replyText,
                    completedAtMs = completedAtMs,
                    forkUpToSeq = forkUpToSeq,
                )
            )
        }
    }
}

/**
 * Projects an ordered list of `FfiStageTurn`s into fine-grained virtualizable `StageDisplayRow`s
 * with globally stable keys, explicit `contentType` tags, and exact typographic spacing (`H-09`).
 */
fun projectTurnsToStageRows(
    turns: List<FfiStageTurn>,
    activeTurnKey: String?,
    isAgentBusy: Boolean,
): List<StageDisplayRow> {
    if (turns.isEmpty()) return emptyList()
    val rawRows = ArrayList<StageDisplayRow>(turns.size * 4)

    turns.forEachIndexed { turnIdx, turn ->
        val isFirstTurn = turnIdx == 0
        val isLastTurn = turnIdx == turns.lastIndex
        val isTurnActive = activeTurnKey != null && turn.key == activeTurnKey
        if (!isTurnActive) {
            val cacheKey = SettledTurnIdentityKey(
                turn = turn,
                isFirstTurn = isFirstTurn,
                isLastTurn = isLastTurn,
                isAgentBusy = isAgentBusy,
            )
            val cached = synchronized(settledTurnCacheLock) { settledTurnCache[cacheKey] }
            if (cached != null) {
                rawRows.addAll(cached)
                return@forEachIndexed
            }
            val projected = ArrayList<StageDisplayRow>(6)
            appendSingleTurnRows(
                out = projected,
                turn = turn,
                isFirstTurn = isFirstTurn,
                isLastTurn = isLastTurn,
                isTurnActive = false,
                isAgentBusy = isAgentBusy,
            )
            synchronized(settledTurnCacheLock) {
                settledTurnCache[cacheKey] = projected
                trimLruCacheIfNeeded(settledTurnCache, SETTLED_TURN_CACHE_MAX_ENTRIES)
            }
            rawRows.addAll(projected)
        } else {
            appendSingleTurnRows(
                out = rawRows,
                turn = turn,
                isFirstTurn = isFirstTurn,
                isLastTurn = isLastTurn,
                isTurnActive = true,
                isAgentBusy = isAgentBusy,
            )
        }
    }

    // Final safety deduplication pass (in-place to avoid copying on the common zero-duplicate path):
    // LazyColumn crashes on duplicate keys if any backend edge case ever produces colliding IDs.
    val seen = HashMap<String, Int>(rawRows.size)
    for (i in rawRows.indices) {
        val row = rawRows[i]
        val count = seen[row.stableKey] ?: 0
        seen[row.stableKey] = count + 1
        if (count > 0) {
            val uniqueKey = "${row.stableKey}#$count"
            rawRows[i] = when (row) {
                is StageDisplayRow.Prompt -> row.copy(stableKey = uniqueKey)
                is StageDisplayRow.StepGroup -> row.copy(stableKey = uniqueKey)
                is StageDisplayRow.Thinking -> row.copy(stableKey = uniqueKey)
                is StageDisplayRow.Tool -> row.copy(stableKey = uniqueKey)
                is StageDisplayRow.MarkdownBlock -> row.copy(stableKey = uniqueKey)
                is StageDisplayRow.Diagram -> row.copy(stableKey = uniqueKey)
                is StageDisplayRow.AgentMessage -> row.copy(stableKey = uniqueKey)
                is StageDisplayRow.ChangesBar -> row.copy(stableKey = uniqueKey)
                is StageDisplayRow.TurnFooter -> row.copy(stableKey = uniqueKey)
                is StageDisplayRow.Wakeup -> row.copy(stableKey = uniqueKey)
                is StageDisplayRow.Compaction -> row.copy(stableKey = uniqueKey)
                is StageDisplayRow.Notice -> row.copy(stableKey = uniqueKey)
                is StageDisplayRow.Working -> row.copy(stableKey = uniqueKey)
            }
        }
    }
    return rawRows
}

/**
 * Returns true if any projected turn contains substantive conversation rows beyond a bare synthetic
 * fallback prompt (mirrors Desktop `SubagentTab`'s `hasTurnContent` helper).
 */
fun hasProviderSubagentTurnContent(turns: List<FfiStageTurn>): Boolean = turns.any { turn ->
    turn.liveSegments.isNotEmpty() ||
        turn.foldedSteps.isNotEmpty() ||
        turn.terminalReply != null ||
        turn.agentMessage != null ||
        turn.notices.isNotEmpty() ||
        turn.compactions.isNotEmpty() ||
        turn.turnDiffs.isNotEmpty()
}

/**
 * Mirrors Desktop `SubagentTab`'s `projectedPromptOnly` guard:
 * returns true when `providerSubagentTurns` only contains a single synthetic fallback prompt
 * (`seq == 0uL`, `messageId == "sub_prompt_<providerSubagentId>"`) and no work or reply rows.
 */
fun isProjectedProviderSubagentPromptOnly(
    turns: List<FfiStageTurn>,
    providerSubagentId: String,
): Boolean {
    if (turns.size != 1 || hasProviderSubagentTurnContent(turns)) {
        return false
    }
    val prompt = turns[0].userPrompt as? FfiTimelineItem.UserPrompt ?: return false
    return prompt.seq == 0uL && prompt.messageId == "sub_prompt_$providerSubagentId"
}

/**
 * Matches `orbit-client-core` placeholder provider-name filter so passing an explicit
 * `fallbackPrompt` never bypasses Rust Core's subtitle filtering.
 */
fun sanitizedProviderFallbackPrompt(raw: String?): String? {
    val trimmed = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return null
    return when (trimmed.lowercase()) {
        "antigravity", "codex", "claude", "claude code", "opencode", "gemini", "gemini cli", "pi" -> null
        else -> trimmed
    }
}

@Immutable
data class ScopedChildSubagent(
    val hostId: String,
    val agent: FfiAgentCard,
)

@Immutable
data class ResolvedSessionSubagent(
    val id: String,
    val hostId: String,
    val parentHostId: String,
    val parentAgentId: String,
    val childAgentId: String?,
    val providerSubagentId: String?,
    val role: String,
    val promptPreview: String,
    val status: FfiToolStatus,
    val avatarSlug: String?,
    val isAwaitingPermission: Boolean,
)

/**
 * Resolves a parent agent card and its owning host across `preferredHostId`,
 * `ui.hostDetailsByHostId`, and `ui.hostDetail` (cross-host safe).
 */
internal fun resolveParentAgentCard(
    ui: OrbitUiState,
    parentHostId: String?,
    parentAgentId: String?,
): Pair<String?, FfiAgentCard?> {
    val cleanAgentId = parentAgentId?.trim()?.takeIf { it.isNotEmpty() } ?: return null to null
    val preferredHostId = parentHostId?.trim()?.takeIf { it.isNotEmpty() }
    if (preferredHostId != null) {
        val preferred = ui.detailForHost(preferredHostId)?.agents
            ?.firstOrNull { it.agentId == cleanAgentId }
        if (preferred != null) return preferredHostId to preferred
    }
    for ((hId, detail) in ui.hostDetailsByHostId) {
        val found = detail.agents.firstOrNull { it.agentId == cleanAgentId }
        if (found != null) return hId to found
    }
    val selectedMatch = ui.hostDetail?.agents?.firstOrNull { it.agentId == cleanAgentId }
    if (selectedMatch != null) return (ui.selectedHostId ?: preferredHostId) to selectedMatch
    return preferredHostId to null
}

/**
 * Collects all non-archived managed child subagents for `(parentHostId, parentAgentId)` across
 * BOTH `ui.hostDetail` and every cached remote host in `ui.hostDetailsByHostId` (cross-host safe).
 */
fun resolveManagedChildSubagents(
    ui: OrbitUiState,
    parentHostId: String,
    parentAgentId: String,
): List<ScopedChildSubagent> {
    val cleanParentHost = parentHostId.trim()
    val cleanParentAgent = parentAgentId.trim()
    if (cleanParentHost.isEmpty() || cleanParentAgent.isEmpty()) return emptyList()

    val seenKeys = LinkedHashSet<String>()
    val result = ArrayList<ScopedChildSubagent>()
    val details = buildList {
        ui.hostDetail?.let { add(it) }
        ui.hostDetailsByHostId.values.forEach { d ->
            if (d.host.hostId != ui.hostDetail?.host?.hostId) {
                add(d)
            }
        }
    }
    for (detail in details) {
        val childHostId = detail.host.hostId
        for (agent in detail.agents) {
            if (agent.agentId == cleanParentAgent && childHostId == cleanParentHost) continue
            if (agent.archivedAtRfc3339 != null) continue
            val declaredParentHost = agent.parentHostId?.trim()?.takeIf { it.isNotEmpty() } ?: childHostId
            if (agent.parentAgentId == cleanParentAgent && declaredParentHost == cleanParentHost) {
                val key = "$childHostId::${agent.agentId}"
                if (seenKeys.add(key)) {
                    result.add(ScopedChildSubagent(hostId = childHostId, agent = agent))
                }
            }
        }
    }
    return result
}

/**
 * Unified session subagent list merging:
 * 1. `ui.agentStage?.insights?.subagents` (preserving cross-host `hostId`/`parentHostId`/`parentAgentId`),
 * 2. Live cross-host & same-host managed children from `ui.hostDetail` + `ui.hostDetailsByHostId`,
 * 3. Live `providerSubagents[parentAgentId]` descriptors on the parent host not yet in insights.
 */
private fun managedAgentSubagentStatus(agent: FfiAgentCard): FfiToolStatus {
    val label = agent.statusLabel.trim().lowercase()
    val isFailed = label.contains("error") || label.contains("fail")
    val isStopped = label == "closed" || label.contains("stopped") || label.contains("cancel")
    return when {
        isFailed -> FfiToolStatus.FAILED
        isStopped -> FfiToolStatus.DENIED
        agent.archivedAtRfc3339 != null -> FfiToolStatus.COMPLETED
        agent.isAwaitingPermission || agent.isSessionInFlight() -> FfiToolStatus.RUNNING
        else -> FfiToolStatus.COMPLETED
    }
}

fun resolveSessionSubagents(ui: OrbitUiState): List<ResolvedSessionSubagent> {
    val parentHostId = ui.selectedHostId?.trim()?.takeIf { it.isNotEmpty() } ?: return emptyList()
    val parentAgentId = ui.selectedAgentId?.trim()?.takeIf { it.isNotEmpty() } ?: return emptyList()
    if (ui.isNewSessionMode) return emptyList()

    val archivedManagedKeys = HashSet<String>()
    val archivedManagedIds = HashSet<String>()
    val details = buildList {
        ui.hostDetail?.let { add(it) }
        ui.hostDetailsByHostId.values.forEach { d ->
            if (d.host.hostId != ui.hostDetail?.host?.hostId) {
                add(d)
            }
        }
    }
    for (detail in details) {
        val hid = detail.host.hostId
        for (agent in detail.archivedAgents) {
            archivedManagedKeys.add("$hid::${agent.agentId}")
            archivedManagedIds.add(agent.agentId)
        }
        for (agent in detail.agents) {
            if (agent.archivedAtRfc3339 != null) {
                archivedManagedKeys.add("$hid::${agent.agentId}")
                archivedManagedIds.add(agent.agentId)
            }
        }
    }

    val managedChildren = resolveManagedChildSubagents(ui, parentHostId, parentAgentId)
    val managedByKey = managedChildren.associateBy { "${it.hostId}::${it.agent.agentId}" }
    val managedById = managedChildren.associateBy { it.agent.agentId }
    val seenManaged = HashSet<String>()
    val seenProvider = HashSet<String>()
    val out = ArrayList<ResolvedSessionSubagent>()

    ui.agentStage?.insights?.subagents.orEmpty().forEach { entry ->
        val childId = entry.childAgentId?.trim()?.takeIf { it.isNotEmpty() }
        val provId = entry.providerSubagentId?.trim()?.takeIf { it.isNotEmpty() }
        val rawEntryHost = entry.hostId?.trim()?.takeIf { it.isNotEmpty() }
        val fallbackManaged = if (rawEntryHost == null && childId != null) managedById[childId] else null
        val entryHost = rawEntryHost ?: fallbackManaged?.hostId ?: parentHostId
        if (childId != null) {
            if ("$entryHost::$childId" in archivedManagedKeys || (rawEntryHost == null && childId in archivedManagedIds)) {
                return@forEach
            }
        }
        val entryParentHost = entry.parentHostId?.trim()?.takeIf { it.isNotEmpty() } ?: parentHostId
        val entryParentAgent = entry.parentAgentId?.trim()?.takeIf { it.isNotEmpty() } ?: parentAgentId
        val liveManaged = childId?.let { managedByKey["$entryHost::$it"] } ?: fallbackManaged
        if (childId != null) {
            seenManaged.add("$entryHost::$childId")
        }
        if (provId != null) {
            seenProvider.add("$entryParentHost::$entryParentAgent::$provId")
        }
        val effectiveStatus = if (liveManaged != null) {
            managedAgentSubagentStatus(liveManaged.agent)
        } else {
            entry.status
        }
        out.add(
            ResolvedSessionSubagent(
                id = entry.id.ifBlank { childId ?: provId ?: "" },
                hostId = entryHost,
                parentHostId = entryParentHost,
                parentAgentId = entryParentAgent,
                childAgentId = childId,
                providerSubagentId = provId,
                role = entry.role.ifBlank { liveManaged?.agent?.title.orEmpty() },
                promptPreview = entry.promptPreview,
                status = effectiveStatus,
                avatarSlug = entry.avatarSlug,
                isAwaitingPermission = liveManaged?.agent?.isAwaitingPermission == true,
            )
        )
    }

    for (child in managedChildren) {
        val key = "${child.hostId}::${child.agent.agentId}"
        if (!seenManaged.add(key)) continue
        val status = managedAgentSubagentStatus(child.agent)
        out.add(
            ResolvedSessionSubagent(
                id = child.agent.agentId,
                hostId = child.hostId,
                parentHostId = child.agent.parentHostId?.trim()?.takeIf { it.isNotEmpty() } ?: parentHostId,
                parentAgentId = child.agent.parentAgentId?.trim()?.takeIf { it.isNotEmpty() } ?: parentAgentId,
                childAgentId = child.agent.agentId,
                providerSubagentId = null,
                role = child.agent.title.ifBlank { child.agent.providerLabel },
                promptPreview = child.agent.taskSummary.orEmpty(),
                status = status,
                avatarSlug = null,
                isAwaitingPermission = child.agent.isAwaitingPermission,
            )
        )
    }

    val parentDetail = ui.detailForHost(parentHostId)
    val parentInFlight = ui.activeAgent?.isSessionInFlight() == true ||
        parentDetail?.agents?.firstOrNull { it.agentId == parentAgentId }?.isSessionInFlight() == true
    parentDetail?.providerSubagents?.get(parentAgentId).orEmpty().forEach { desc ->
        val provKey = "$parentHostId::$parentAgentId::${desc.subagentId}"
        if (!seenProvider.add(provKey)) return@forEach
        val status = when (desc.status) {
            FfiProviderSubagentStatus.RUNNING ->
                if (parentInFlight) FfiToolStatus.RUNNING else FfiToolStatus.COMPLETED
            FfiProviderSubagentStatus.COMPLETED -> FfiToolStatus.COMPLETED
            FfiProviderSubagentStatus.FAILED -> FfiToolStatus.FAILED
            FfiProviderSubagentStatus.CANCELED -> FfiToolStatus.DENIED
        }
        out.add(
            ResolvedSessionSubagent(
                id = desc.subagentId,
                hostId = parentHostId,
                parentHostId = parentHostId,
                parentAgentId = desc.parentAgentId.ifBlank { parentAgentId },
                childAgentId = null,
                providerSubagentId = desc.subagentId,
                role = desc.title.ifBlank { desc.subagentId },
                promptPreview = sanitizedProviderFallbackPrompt(desc.subtitle).orEmpty(),
                status = status,
                avatarSlug = null,
                isAwaitingPermission = false,
            )
        )
    }

    return out
}
