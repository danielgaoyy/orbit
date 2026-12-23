package dev.orbit.android.store

import java.util.Locale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import uniffi.orbit_ffi_uniffi.FfiAgentStage
import uniffi.orbit_ffi_uniffi.FfiAgentStageDelta
import uniffi.orbit_ffi_uniffi.FfiAgentStagePrependDelta
import uniffi.orbit_ffi_uniffi.FfiAgentStagePrependRequest
import uniffi.orbit_ffi_uniffi.FfiConnectionState
import uniffi.orbit_ffi_uniffi.FfiHostCard
import uniffi.orbit_ffi_uniffi.FfiPendingPlanApproval
import uniffi.orbit_ffi_uniffi.FfiProviderKind
import uniffi.orbit_ffi_uniffi.FfiPushPreferences
import uniffi.orbit_ffi_uniffi.FfiReasoningEffort
import uniffi.orbit_ffi_uniffi.FfiRewindAgentResult
import uniffi.orbit_ffi_uniffi.FfiRewindPreview
import uniffi.orbit_ffi_uniffi.FfiSessionMode
import uniffi.orbit_ffi_uniffi.FfiStageTurn
import uniffi.orbit_ffi_uniffi.FfiTimelineItem
import uniffi.orbit_ffi_uniffi.FfiToolCallDetail
import uniffi.orbit_ffi_uniffi.FfiTurnLiveSegment
import uniffi.orbit_ffi_uniffi.GuardianAssessment
import uniffi.orbit_ffi_uniffi.GuardianRiskLevel
import uniffi.orbit_ffi_uniffi.GuardianDecision
import uniffi.orbit_ffi_uniffi.PlanApprovalAction
import uniffi.orbit_ffi_uniffi.ProviderKind
import uniffi.orbit_ffi_uniffi.PushPreferences
import uniffi.orbit_ffi_uniffi.ReasoningEffort
import uniffi.orbit_ffi_uniffi.SessionMode

/**
 * Stationary right-circle composer action state (Codex-style voice reuse: NEVER an extra mic button).
 */
enum class ComposerRightActionState {
    /** Empty draft + idle agent -> tap to start voice dictation. */
    VOICE,
    /** Voice dictation currently active -> tap to stop & commit recognized text. */
    RECORDING_STOP,
    /** Text or context/attachment present + idle agent -> tap to send prompt. */
    SEND,
    /** Agent running + empty draft -> tap to interrupt/stop active turn. */
    STOP,
    /** Agent running + text/attachment present -> tap to enqueue steer/follow-up prompt. */
    QUEUE,
}

object ComposerActionReducer {
    fun resolve(
        isRecordingVoice: Boolean,
        isAgentRunning: Boolean,
        canSend: Boolean,
    ): ComposerRightActionState = when {
        isRecordingVoice -> ComposerRightActionState.RECORDING_STOP
        isAgentRunning && canSend -> ComposerRightActionState.QUEUE
        isAgentRunning -> ComposerRightActionState.STOP
        canSend -> ComposerRightActionState.SEND
        else -> ComposerRightActionState.VOICE
    }
}

/**
 * Pure stage delta merge supporting `auxUnchanged` insight stability and tail-pagination metadata.
 */
data class StageMergeOutcome(
    val stage: FfiAgentStage,
    val hasOlderTurns: Boolean,
    val oldestLoadedSeq: ULong,
    val auxRevision: ULong,
    val hasOlderHistory: Boolean = hasOlderTurns,
    val activeTurnKey: String? = null,
    val pendingPlanApproval: FfiPendingPlanApproval? = null,
    val windowStartTurnIndex: UInt = 0u,
)

/**
 * Pure incremental prepend-delta merge outcome for 1-screen older-history pagination (`H-10`).
 */
data class StagePrependOutcome(
    val stage: FfiAgentStage,
    val hasOlderTurns: Boolean,
    val hasOlderHistory: Boolean,
    val oldestLoadedSeq: ULong,
    val auxRevision: ULong,
    val prependedTurnCount: Int,
    val replacedHeadCount: Int,
    val activeTurnKey: String? = null,
    val pendingPlanApproval: FfiPendingPlanApproval? = null,
) {
    /** True when the prepend delta actually prepended new turns or updated head turn(s). */
    val madeHeadProgress: Boolean
        get() = prependedTurnCount > 0 || replacedHeadCount > 0
}

/**
 * Outcome of invoking `loadOlderStagePrependParity`: distinguishes synchronous prepend merges
 * from asynchronous remote daemon page loads that arrive via `TimelineChanged`.
 */
data class StageLoadOlderParityResult(
    val outcome: StagePrependOutcome?,
    val requestedRemoteLoad: Boolean,
    val usedFallbackFull: Boolean,
) {
    /**
     * True when `loadOlderAgentTimeline` dispatched an async remote daemon fetch whose events
     * have not yet arrived in `outcome` (`P0-2` — callers must wait rather than spinning).
     */
    val isAwaitingRemoteTimeline: Boolean
        get() = requestedRemoteLoad && (outcome == null || !outcome.madeHeadProgress)
}

object StageDeltaReducer {
    /**
     * Returns the earliest timeline sequence present in [turn] (`> 0`), or `0uL` when empty.
     */
    fun earliestSeqInTurn(turn: FfiStageTurn): ULong {
        var best = ULong.MAX_VALUE
        fun record(seq: ULong) {
            if (seq > 0uL && seq < best) best = seq
        }
        fun recordItem(item: FfiTimelineItem?) {
            when (item) {
                is FfiTimelineItem.UserPrompt -> record(item.seq)
                is FfiTimelineItem.AssistantThinking -> record(item.seq)
                is FfiTimelineItem.AssistantMessage -> record(item.seq)
                is FfiTimelineItem.ToolCall -> record(item.seq)
                is FfiTimelineItem.PermissionRequest -> record(item.seq)
                is FfiTimelineItem.QuestionRequest -> record(item.seq)
                is FfiTimelineItem.Notice -> record(item.seq)
                is FfiTimelineItem.AgentMessage -> record(item.seq)
                null -> Unit
            }
        }
        if (turn.anchorSeq > 0uL) record(turn.anchorSeq)
        recordItem(turn.userPrompt)
        recordItem(turn.agentMessage)
        recordItem(turn.foldedSteps.firstOrNull())
        recordItem(turn.terminalReply)
        recordItem(turn.notices.firstOrNull())
        turn.compactions.firstOrNull()?.let { record(it.seq) }
        val segs = turn.displaySegments ?: turn.liveSegments
        for (seg in segs) {
            when (seg) {
                is FfiTurnLiveSegment.StepGroup -> {
                    record(seg.firstSeq)
                    recordItem(seg.items.firstOrNull())
                }
                is FfiTurnLiveSegment.AssistantMessage -> recordItem(seg.item)
                is FfiTurnLiveSegment.AgentMessage -> recordItem(seg.item)
                is FfiTurnLiveSegment.Notice -> recordItem(seg.item)
                is FfiTurnLiveSegment.Compaction,
                is FfiTurnLiveSegment.Wakeup,
                -> Unit
            }
        }
        return if (best == ULong.MAX_VALUE) 0uL else best
    }

    /**
     * True when the full-session outline proves earlier prompts exist before the earliest loaded seq
     * (`outline_proves_older` parity with HarmonyOS & iOS `OrbitStageStreamState.outlineProvesOlder`).
     */
    fun outlineProvesOlder(
        stage: FfiAgentStage?,
        oldestLoadedSeq: ULong,
    ): Boolean {
        if (stage == null) return false
        val prompts = stage.insights.outlinePrompts
        if (prompts.isEmpty()) return false
        val effectiveOldest = if (oldestLoadedSeq > 0uL) {
            oldestLoadedSeq
        } else {
            stage.turns.firstOrNull()?.let { earliestSeqInTurn(it) } ?: 0uL
        }
        if (effectiveOldest <= 1uL) return false
        if (prompts.any { it.seq > 0uL && it.seq < effectiveOldest }) return true
        return prompts.size > stage.turns.size
    }

    /**
     * Authoritative older-history flag combining local windowed turns and remote/replica origin
     * proofs (`timeline_reached_origin` / `outline_proves_older`).
     */
    fun hasOlderHistory(
        hasOlderTurns: Boolean,
        hasOlderHistory: Boolean,
        outlineProvesOlder: Boolean = false,
    ): Boolean = hasOlderTurns || hasOlderHistory || outlineProvesOlder

    fun merge(
        prevStage: FfiAgentStage?,
        hostId: String,
        agentId: String,
        delta: FfiAgentStageDelta,
    ): StageMergeOutcome {
        val sameStage = prevStage != null &&
            prevStage.hostId == hostId &&
            (prevStage.agent?.agentId ?: agentId) == agentId
        val incremental = prevStage != null &&
            sameStage &&
            !delta.reset &&
            delta.replaceFromTurnIndex <= prevStage.turns.size.toUInt()
        val previous = if (incremental) prevStage else null
        val aux = if (delta.auxUnchanged) previous else null
        val resolvedPlanApproval = if (aux != null) aux.pendingPlanApproval else delta.pendingPlanApproval
        val mergedTurns = if (previous == null) {
            delta.changedTurns
        } else {
            val prevTurns = previous.turns
            val keepPrefix = delta.replaceFromTurnIndex.coerceAtMost(prevTurns.size.toUInt()).toInt()
            val changed = delta.changedTurns
            when {
                keepPrefix == prevTurns.size && changed.isEmpty() -> prevTurns
                keepPrefix == 0 -> changed
                else -> ArrayList<FfiStageTurn>(keepPrefix + changed.size).apply {
                    addAll(prevTurns.subList(0, keepPrefix))
                    addAll(changed)
                }
            }
        }
        val mergedStage = FfiAgentStage(
            revision = delta.revision,
            hostId = delta.hostId,
            agent = delta.agent ?: previous?.agent,
            turns = mergedTurns,
            pendingPermissions = aux?.pendingPermissions ?: delta.pendingPermissions,
            pendingQuestions = aux?.pendingQuestions ?: delta.pendingQuestions,
            sessionTurnDiffs = aux?.sessionTurnDiffs ?: delta.sessionTurnDiffs,
            insights = aux?.insights ?: delta.insights,
            latestSeq = delta.latestSeq,
            pendingPlanApproval = resolvedPlanApproval,
        )
        val outlineOlder = outlineProvesOlder(mergedStage, delta.oldestLoadedSeq)
        val effectiveOlderHistory = hasOlderHistory(delta.hasOlderTurns, delta.hasOlderHistory, outlineOlder)
        return StageMergeOutcome(
            stage = mergedStage,
            hasOlderTurns = effectiveOlderHistory,
            oldestLoadedSeq = delta.oldestLoadedSeq,
            auxRevision = delta.auxRevision,
            hasOlderHistory = effectiveOlderHistory,
            activeTurnKey = delta.activeTurnKey,
            pendingPlanApproval = resolvedPlanApproval,
            windowStartTurnIndex = delta.windowStartTurnIndex,
        )
    }

    /**
     * Applies an incremental `FfiAgentStagePrependDelta` onto `prevStage`, preserving unchanged
     * suffix turns and `sessionTurnDiffs` (when `omitSessionDiffs = true`).
     * Returns `null` when `delta.fallbackFull` is true so callers can fall back to full delta reload.
     */
    fun applyStagePrependDelta(
        prevStage: FfiAgentStage?,
        hostId: String,
        agentId: String,
        delta: FfiAgentStagePrependDelta,
    ): StagePrependOutcome? {
        if (delta.fallbackFull) return null
        val sameStage = prevStage != null &&
            prevStage.hostId == hostId &&
            (prevStage.agent?.agentId ?: agentId) == agentId
        val samePrev = if (sameStage) prevStage else null
        val baseTurns = samePrev?.turns ?: emptyList()
        val baseSize = baseTurns.size
        val prepended = delta.prependedTurns
        val prependedSize = prepended.size
        val replaceHead = delta.replaceHeadCount.coerceAtMost(baseSize.toUInt()).toInt()
        val keptBaseCount = baseSize - replaceHead
        val tailChanged = delta.tailChangedTurns
        val mergedTurns = when {
            prependedSize == 0 && replaceHead == 0 && tailChanged.isEmpty() -> baseTurns
            tailChanged.isEmpty() -> {
                if (keptBaseCount == 0) {
                    prepended
                } else {
                    ArrayList<FfiStageTurn>(prependedSize + keptBaseCount).apply {
                        if (prependedSize > 0) addAll(prepended)
                        addAll(baseTurns.subList(replaceHead, baseSize))
                    }
                }
            }
            else -> {
                val afterHeadSize = prependedSize + keptBaseCount
                val tailFrom = delta.tailReplaceFromTurnIndex.coerceAtMost(afterHeadSize.toUInt()).toInt()
                if (tailFrom == 0) {
                    tailChanged
                } else {
                    val prependedKeep = minOf(tailFrom, prependedSize)
                    val baseKeep = (tailFrom - prependedKeep).coerceAtLeast(0)
                    ArrayList<FfiStageTurn>(tailFrom + tailChanged.size).apply {
                        if (prependedKeep > 0) {
                            addAll(if (prependedKeep == prependedSize) prepended else prepended.subList(0, prependedKeep))
                        }
                        if (baseKeep > 0) {
                            addAll(baseTurns.subList(replaceHead, replaceHead + baseKeep))
                        }
                        addAll(tailChanged)
                    }
                }
            }
        }
        val aux = if (delta.auxUnchanged) samePrev else null
        val resolvedPlanApproval = if (aux != null) aux.pendingPlanApproval else delta.pendingPlanApproval
        val preservedSessionDiffs = when {
            aux != null -> aux.sessionTurnDiffs
            delta.sessionTurnDiffs.isNotEmpty() -> delta.sessionTurnDiffs
            samePrev != null -> samePrev.sessionTurnDiffs
            else -> emptyList()
        }
        val mergedStage = FfiAgentStage(
            revision = delta.revision,
            hostId = delta.hostId,
            agent = delta.agent ?: samePrev?.agent,
            turns = mergedTurns,
            pendingPermissions = aux?.pendingPermissions ?: delta.pendingPermissions,
            pendingQuestions = aux?.pendingQuestions ?: delta.pendingQuestions,
            sessionTurnDiffs = preservedSessionDiffs,
            insights = aux?.insights ?: delta.insights,
            latestSeq = delta.latestSeq,
            pendingPlanApproval = resolvedPlanApproval,
        )
        val outlineOlder = outlineProvesOlder(mergedStage, delta.oldestLoadedSeq)
        val effectiveOlder = hasOlderHistory(delta.hasOlderTurns, delta.hasOlderHistory, outlineOlder)
        return StagePrependOutcome(
            stage = mergedStage,
            hasOlderTurns = delta.hasOlderTurns,
            hasOlderHistory = effectiveOlder,
            oldestLoadedSeq = delta.oldestLoadedSeq,
            auxRevision = delta.auxRevision,
            prependedTurnCount = prependedSize,
            replacedHeadCount = replaceHead,
            activeTurnKey = delta.activeTurnKey,
            pendingPlanApproval = resolvedPlanApproval,
        )
    }

    /**
     * Computes the restored LazyColumn index after older turns are prepended at the top so the
     * user's reading viewport remains anchored to the exact same turn key and pixel offset.
     */
    fun resolvePrependedAnchorIndex(
        anchorTurnKey: String?,
        newTurnKeys: List<String>,
        fallbackPrependDelta: Int,
    ): Int? {
        if (newTurnKeys.isEmpty()) return null
        if (!anchorTurnKey.isNullOrEmpty()) {
            val idx = newTurnKeys.indexOf(anchorTurnKey)
            if (idx >= 0) return idx
        }
        return fallbackPrependDelta.coerceIn(0, newTurnKeys.lastIndex)
    }
}

/**
 * Loads one screen of older timeline history:
 * 1. Fast local window expansion (`agent_stage_turns_slice`, 20 turns, <2ms, zero network RPC)
 *    when `stageWindowStartTurnIndex > 0`.
 * 2. Otherwise dispatches a remote page fetch (`limitEvents = 200`) and commits synchronous
 *    cache hits directly into `OrbitAndroidStore._state` (or parks `markAwaitingRemoteOlderPrepend`
 *    without a wasted pre-reply `agentStagePrependDelta` call).
 */
suspend fun OrbitAndroidStore.loadOlderStagePrependParity(
    hostId: String,
    agentId: String,
    currentStage: FfiAgentStage,
    sinceAuxRevision: ULong?,
    limitEvents: UInt = 200u,
    localPageSize: UInt = 20u,
): StageLoadOlderParityResult {
    val emptyResult = StageLoadOlderParityResult(
        outcome = null,
        requestedRemoteLoad = false,
        usedFallbackFull = false,
    )
    val scope = captureHostScope(hostId) ?: return emptyResult
    val activeCore = core ?: coreReady.await() ?: return emptyResult
    fun isTargetStillCurrent(): Boolean {
        if (!isScopeCurrent(scope)) return false
        val snap = state.value
        return snap.selectedHostId?.trim() == scope.hostId &&
            snap.selectedAgentId == agentId &&
            !snap.isNewSessionMode
    }
    if (!isTargetStillCurrent()) return emptyResult

    return withContext(Dispatchers.IO) {
        // 1. Instant local turn-window reveal when Rust already holds older turns locally.
        val currentWindowStart = state.value.stageWindowStartTurnIndex
        if (currentWindowStart > 0u) {
            val step = localPageSize.coerceAtLeast(1u)
            val nextWindowStart = if (currentWindowStart > step) currentWindowStart - step else 0u
            val sliceCount = currentWindowStart - nextWindowStart
            val olderSlice = try {
                activeCore.agentStageTurnsSlice(
                    hostId = hostId,
                    agentId = agentId,
                    startTurnIndex = nextWindowStart,
                    count = sliceCount,
                )
            } catch (ce: CancellationException) {
                throw ce
            } catch (_: Throwable) {
                emptyList()
            }
            if (!isTargetStillCurrent()) return@withContext emptyResult
            if (olderSlice.isNotEmpty()) {
                val existingKeys = currentStage.turns.asSequence().map { it.key }.toHashSet()
                val dedupedOlder = olderSlice.filter { it.key !in existingKeys }
                val mergedTurns = ArrayList<FfiStageTurn>(dedupedOlder.size + currentStage.turns.size).apply {
                    addAll(dedupedOlder)
                    addAll(currentStage.turns)
                }
                val mergedStage = currentStage.copy(turns = mergedTurns)
                val earliest = mergedTurns.firstOrNull()?.let { StageDeltaReducer.earliestSeqInTurn(it) }
                    ?: state.value.stageOldestLoadedSeq
                val moreLocal = nextWindowStart > 0u
                val moreRemote = moreLocal ||
                    state.value.stageHasOlderTurns ||
                    StageDeltaReducer.outlineProvesOlder(mergedStage, earliest)
                val localOutcome = StagePrependOutcome(
                    stage = mergedStage,
                    hasOlderTurns = moreLocal,
                    hasOlderHistory = moreRemote,
                    oldestLoadedSeq = earliest,
                    auxRevision = sinceAuxRevision ?: state.value.stageAuxRevision,
                    prependedTurnCount = dedupedOlder.size,
                    replacedHeadCount = 0,
                    activeTurnKey = null,
                    pendingPlanApproval = mergedStage.pendingPlanApproval,
                )
                commitStagePrependOutcome(
                    hostId = hostId,
                    agentId = agentId,
                    outcome = localOutcome,
                    windowStartTurnIndex = nextWindowStart,
                )
                return@withContext StageLoadOlderParityResult(
                    outcome = localOutcome,
                    requestedRemoteLoad = false,
                    usedFallbackFull = false,
                )
            }
        }

        // 2. Dispatch remote older-history fetch; avoid wasting a pre-reply `agentStagePrependDelta`
        //    when an async remote fetch was just queued and will arrive via `TimelineChanged`.
        val requestedRemote = try {
            activeCore.loadOlderAgentTimeline(hostId, agentId, limitEvents)
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Throwable) {
            false
        }
        if (!isTargetStillCurrent()) return@withContext emptyResult

        if (requestedRemote) {
            markAwaitingRemoteOlderPrepend(hostId, agentId)
            return@withContext StageLoadOlderParityResult(
                outcome = null,
                requestedRemoteLoad = true,
                usedFallbackFull = false,
            )
        }

        val turns = currentStage.turns
        val req = FfiAgentStagePrependRequest(
            hostId = hostId,
            agentId = agentId,
            sinceRevision = currentStage.revision,
            sinceAuxRevision = sinceAuxRevision?.takeIf { it > 0uL },
            knownFirstTurnKey = turns.firstOrNull()?.key.orEmpty(),
            knownSecondTurnKey = turns.getOrNull(1)?.key.orEmpty(),
            knownTailTurnKey = turns.lastOrNull()?.key.orEmpty(),
            knownTurnCount = turns.size.toUInt(),
            knownLatestSeq = currentStage.latestSeq.takeIf { it > 0uL },
            omitSessionDiffs = true,
        )
        val delta = try {
            activeCore.agentStagePrependDelta(req = req)
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Throwable) {
            null
        }
        if (!isTargetStillCurrent()) return@withContext emptyResult

        if (delta == null) {
            return@withContext StageLoadOlderParityResult(
                outcome = null,
                requestedRemoteLoad = false,
                usedFallbackFull = true,
            )
        }
        val applied = StageDeltaReducer.applyStagePrependDelta(currentStage, hostId, agentId, delta)
        val result = StageLoadOlderParityResult(
            outcome = applied,
            requestedRemoteLoad = false,
            usedFallbackFull = delta.fallbackFull,
        )
        if (applied != null && applied.madeHeadProgress) {
            clearAwaitingRemoteOlderPrepend(hostId, agentId)
            commitStagePrependOutcome(
                hostId = hostId,
                agentId = agentId,
                outcome = applied,
                windowStartTurnIndex = 0u,
            )
        }
        result
    }
}

/** Convenience parity alias for windowed turn slice retrieval (`H-10`). */
suspend fun OrbitAndroidStore.agentStageTurnsSliceParity(
    hostId: String,
    agentId: String,
    startTurnIndex: UInt,
    count: UInt,
): List<FfiStageTurn> = fetchStageTurnsSlice(
    hostId = hostId,
    agentId = agentId,
    startTurnIndex = startTurnIndex,
    count = count,
)

/** Convenience parity alias for host-scoped rewind file preview (`H-15`). */
suspend fun OrbitAndroidStore.previewRewindAgentParity(
    hostId: String? = null,
    agentId: String,
    toSeq: ULong,
): OrbitScopedOutcome<FfiRewindPreview> = previewRewindAgent(
    hostId = hostId,
    agentId = agentId,
    toSeq = toSeq,
)

/** Executes a host-scoped rewind to right before `toBeforeSeq` (`H-15`). */
suspend fun OrbitAndroidStore.rewindAgentParity(
    hostId: String? = null,
    agentId: String,
    toBeforeSeq: ULong,
    restoreFiles: Boolean,
): OrbitScopedOutcome<FfiRewindAgentResult> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to rewind conversation",
) { activeCore, hid ->
    activeCore.rewindAgent(
        hostId = hid,
        agentId = agentId,
        toBeforeSeq = toBeforeSeq,
        restoreFiles = restoreFiles,
    )
}

/**
 * Pure Plan Approval detector & submission payload helper aligned with Desktop `plan-review-card-model.ts`.
 */
data class PlanApprovalSpec(
    val requestId: String,
    val headerTitle: String,
    val planMarkdown: String,
)

data class PlanApprovalSubmitPayload(
    val action: PlanApprovalAction,
    val editedPlanMarkdown: String?,
    val feedback: String?,
    val targetMode: SessionMode?,
)

object PlanApprovalReducer {
    private val GENERIC_PLAN_TITLES = setOf(
        "exitplanmode",
        "exit_plan_mode",
        "plan approval",
        "review implementation plan",
        "approve tool execution",
    )

    fun isPlanApproval(permission: FfiTimelineItem.PermissionRequest): Boolean {
        val titleLower = permission.title.trim().lowercase(Locale.ROOT)
        return isPlanApprovalGate(permission, titleLower)
    }

    private fun isPlanApprovalGate(
        permission: FfiTimelineItem.PermissionRequest,
        titleLower: String,
    ): Boolean {
        if (titleLower.contains("exitplanmode") ||
            titleLower.contains("exit_plan_mode") ||
            titleLower.contains("plan approval") ||
            titleLower.contains("implementation plan")
        ) {
            return true
        }
        val detailTool = (permission.detail as? FfiToolCallDetail.Generic)?.toolName?.trim()
        if (detailTool != null &&
            (detailTool.equals("exitplanmode", ignoreCase = true) ||
                detailTool.equals("exit_plan_mode", ignoreCase = true))
        ) {
            return true
        }
        return permission.allowedDecisions.any { raw ->
            val trimmed = raw.trim()
            trimmed.equals("approve_and_build", ignoreCase = true) ||
                trimmed.equals("request_changes", ignoreCase = true)
        }
    }

    fun detectPlanApproval(permission: FfiTimelineItem.PermissionRequest): PlanApprovalSpec? {
        val rawTitle = permission.title.trim()
        val titleLower = rawTitle.lowercase(Locale.ROOT)
        if (!isPlanApprovalGate(permission, titleLower)) return null

        val extractedMarkdown = extractPlanMarkdown(permission)
        val headerTitle = if (rawTitle.isEmpty() ||
            titleLower in GENERIC_PLAN_TITLES ||
            titleLower.startsWith("claude wants to use exitplanmode")
        ) {
            "Implementation Plan"
        } else {
            rawTitle
        }
        return PlanApprovalSpec(
            requestId = permission.requestId,
            headerTitle = headerTitle,
            planMarkdown = extractedMarkdown,
        )
    }

    private fun extractPlanMarkdown(permission: FfiTimelineItem.PermissionRequest): String {
        val generic = permission.detail as? FfiToolCallDetail.Generic
        if (generic != null && generic.argumentsJson.isNotBlank()) {
            extractJsonStringField(generic.argumentsJson, "plan")?.let { return it }
        }
        return permission.commandOrPath.ifBlank { permission.title }
    }

    /**
     * Linear, non-recursive JSON string-field extractor avoiding Java/ART Regex backtracking
     * `StackOverflowError` on multi-KB plan payloads and skipping quoted string bodies cleanly.
     */
    internal fun extractJsonStringField(json: String, fieldName: String): String? {
        val len = json.length
        var i = 0
        while (i < len) {
            if (json[i] == '"') {
                val strStart = i + 1
                var j = strStart
                var keyHasEscape = false
                while (j < len) {
                    val c = json[j]
                    if (c == '\\') {
                        keyHasEscape = true
                        j += 2
                    } else if (c == '"') {
                        break
                    } else {
                        j++
                    }
                }
                if (j >= len) return null
                val isTargetKey = if (!keyHasEscape) {
                    (j - strStart) == fieldName.length &&
                        json.regionMatches(strStart, fieldName, 0, fieldName.length)
                } else {
                    unescapeJsonString(json.substring(strStart, j)) == fieldName
                }
                var k = j + 1
                while (k < len && isJsonWhitespace(json[k])) k++
                if (isTargetKey && k < len && json[k] == ':') {
                    k++
                    while (k < len && isJsonWhitespace(json[k])) k++
                    if (k < len && json[k] == '"') {
                        val valStart = k + 1
                        var v = valStart
                        var valHasEscape = false
                        while (v < len) {
                            val vc = json[v]
                            if (vc == '\\') {
                                valHasEscape = true
                                v += 2
                            } else if (vc == '"') {
                                val rawVal = json.substring(valStart, v)
                                return if (valHasEscape) unescapeJsonString(rawVal) else rawVal
                            } else {
                                v++
                            }
                        }
                        return null
                    }
                }
                i = j + 1
            } else {
                i++
            }
        }
        return null
    }

    private fun isJsonWhitespace(ch: Char): Boolean =
        ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n'

    internal fun unescapeJsonString(escaped: String): String {
        val out = StringBuilder(escaped.length)
        var i = 0
        while (i < escaped.length) {
            val ch = escaped[i]
            if (ch == '\\' && i + 1 < escaped.length) {
                when (val next = escaped[i + 1]) {
                    '\\' -> { out.append('\\'); i += 2 }
                    '"' -> { out.append('"'); i += 2 }
                    '/' -> { out.append('/'); i += 2 }
                    'n' -> { out.append('\n'); i += 2 }
                    'r' -> { out.append('\r'); i += 2 }
                    't' -> { out.append('\t'); i += 2 }
                    'b' -> { out.append('\b'); i += 2 }
                    'f' -> { out.append('\u000C'); i += 2 }
                    'u' -> {
                        if (i + 5 < escaped.length) {
                            val code = escaped.substring(i + 2, i + 6).toIntOrNull(16)
                            if (code != null) {
                                out.append(code.toChar())
                                i += 6
                                continue
                            }
                        }
                        out.append("\\u")
                        i += 2
                    }
                    else -> { out.append(next); i += 2 }
                }
            } else {
                out.append(ch)
                i++
            }
        }
        return out.toString()
    }

    fun buildSubmitPayload(
        action: PlanApprovalAction,
        originalMarkdown: String,
        draftMarkdown: String,
        feedback: String,
    ): PlanApprovalSubmitPayload {
        if (action == PlanApprovalAction.DISMISS) {
            return PlanApprovalSubmitPayload(
                action = action,
                editedPlanMarkdown = null,
                feedback = null,
                targetMode = null,
            )
        }
        val modified = originalMarkdown.replace("\r\n", "\n").trim() !=
            draftMarkdown.replace("\r\n", "\n").trim()
        val trimmedFeedback = feedback.trim().takeIf { it.isNotEmpty() }
        return PlanApprovalSubmitPayload(
            action = action,
            editedPlanMarkdown = if (modified) draftMarkdown else null,
            feedback = trimmedFeedback,
            targetMode = if (action == PlanApprovalAction.APPROVE_AND_BUILD) SessionMode.Default else null,
        )
    }
}

/**
 * Pure overview telemetry & safe low-risk batch approval policy.
 *
 * Security invariant: NEVER includes plan approvals, shell commands with destructive verbs,
 * or non-read/non-safe operations in batch auto-approve candidates.
 */
enum class OverviewHealthTone {
    CALM,
    ACTIVE,
    ATTENTION,
    OFFLINE,
}

data class OverviewCalmSummary(
    val tone: OverviewHealthTone,
    val onlineHostCount: Int,
    val totalHostCount: Int,
    val runningAgentCount: Int,
    val pendingDecisionCount: Int,
    val offlineHostCount: Int,
)

object HostRefreshPolicy {
    fun isOnline(state: FfiConnectionState?): Boolean =
        state == FfiConnectionState.ONLINE_DIRECT || state == FfiConnectionState.ONLINE_RELAY

    fun isConnecting(state: FfiConnectionState?): Boolean =
        state == FfiConnectionState.CONNECTING_DIRECT || state == FfiConnectionState.CONNECTING_RELAY

    /**
     * Passive actions (pull-to-refresh, host switch, deep-link open) only initiate
     * `connectHost` when the host is disconnected or unknown. Online and already-connecting
     * hosts preserve their live encrypted session for immediate in-band refresh.
     */
    fun shouldConnectOnRefresh(state: FfiConnectionState?): Boolean =
        !isOnline(state) && !isConnecting(state)
}

object OverviewSafetyReducer {
    fun isSafeLowRiskBatchCandidate(
        permission: FfiTimelineItem.PermissionRequest,
        assessment: GuardianAssessment?,
    ): Boolean =
        assessment?.riskLevel == GuardianRiskLevel.LOW &&
            assessment.decision != GuardianDecision.AUTO_DENY &&
            permission.resolvedDecision == null &&
            (permission.detail is FfiToolCallDetail.FileRead || permission.detail is FfiToolCallDetail.Search) &&
            "allow" in permission.allowedDecisions &&
            !PlanApprovalReducer.isPlanApproval(permission)

    fun summarizeFleet(
        hosts: List<FfiHostCard>,
        runningAgentCount: Int,
        pendingDecisionCount: Int,
    ): OverviewCalmSummary {
        val online = hosts.count { HostRefreshPolicy.isOnline(it.connectionState) }
        val offline = hosts.count { it.connectionState == FfiConnectionState.DISCONNECTED }
        val tone = when {
            pendingDecisionCount > 0 -> OverviewHealthTone.ATTENTION
            hosts.isNotEmpty() && online == 0 -> OverviewHealthTone.OFFLINE
            runningAgentCount > 0 -> OverviewHealthTone.ACTIVE
            else -> OverviewHealthTone.CALM
        }
        return OverviewCalmSummary(
            tone = tone,
            onlineHostCount = online,
            totalHostCount = hosts.size,
            runningAgentCount = runningAgentCount,
            pendingDecisionCount = pendingDecisionCount,
            offlineHostCount = offline,
        )
    }
}

/**
 * Lossless conversions between UniFFI Contract v2 `Ffi*` records and newly exported M2-Core types.
 */
object OrbitFfiTypeBridge {
    fun toProviderKind(p: FfiProviderKind): ProviderKind = when (p) {
        FfiProviderKind.ANTIGRAVITY -> ProviderKind.ANTIGRAVITY
        FfiProviderKind.CODEX -> ProviderKind.CODEX
        FfiProviderKind.CLAUDE_CODE -> ProviderKind.CLAUDE_CODE
        FfiProviderKind.OPEN_CODE -> ProviderKind.OPEN_CODE
        FfiProviderKind.GEMINI_CLI -> ProviderKind.GEMINI_CLI
        FfiProviderKind.CURSOR_AGENT -> ProviderKind.CURSOR_AGENT
        FfiProviderKind.COPILOT -> ProviderKind.COPILOT
        FfiProviderKind.GOOSE -> ProviderKind.GOOSE
        FfiProviderKind.PI -> ProviderKind.PI
        FfiProviderKind.KIMI -> ProviderKind.KIMI
        FfiProviderKind.CLINE -> ProviderKind.CLINE
        FfiProviderKind.MISTRAL_VIBE -> ProviderKind.MISTRAL_VIBE
        FfiProviderKind.AUGMENT -> ProviderKind.AUGMENT
        FfiProviderKind.DSH -> ProviderKind.DSH
        FfiProviderKind.ACP -> ProviderKind.ACP
    }

    fun fromProviderKind(p: ProviderKind): FfiProviderKind = when (p) {
        ProviderKind.ANTIGRAVITY -> FfiProviderKind.ANTIGRAVITY
        ProviderKind.CODEX -> FfiProviderKind.CODEX
        ProviderKind.CLAUDE_CODE -> FfiProviderKind.CLAUDE_CODE
        ProviderKind.OPEN_CODE -> FfiProviderKind.OPEN_CODE
        ProviderKind.GEMINI_CLI -> FfiProviderKind.GEMINI_CLI
        ProviderKind.CURSOR_AGENT -> FfiProviderKind.CURSOR_AGENT
        ProviderKind.COPILOT -> FfiProviderKind.COPILOT
        ProviderKind.GOOSE -> FfiProviderKind.GOOSE
        ProviderKind.PI -> FfiProviderKind.PI
        ProviderKind.KIMI -> FfiProviderKind.KIMI
        ProviderKind.CLINE -> FfiProviderKind.CLINE
        ProviderKind.MISTRAL_VIBE -> FfiProviderKind.MISTRAL_VIBE
        ProviderKind.AUGMENT -> FfiProviderKind.AUGMENT
        ProviderKind.DSH -> FfiProviderKind.DSH
        ProviderKind.ACP -> FfiProviderKind.ACP
    }

    fun toSessionMode(mode: FfiSessionMode): SessionMode = when (mode) {
        FfiSessionMode.Default -> SessionMode.Default
        FfiSessionMode.Auto -> SessionMode.Auto
        FfiSessionMode.Plan -> SessionMode.Plan
        FfiSessionMode.AcceptEdits -> SessionMode.AcceptEdits
        FfiSessionMode.FullAccess -> SessionMode.FullAccess
        is FfiSessionMode.Custom -> SessionMode.Custom(mode.name)
    }

    fun toReasoningEffort(effort: FfiReasoningEffort): ReasoningEffort = when (effort) {
        FfiReasoningEffort.OFF -> ReasoningEffort.OFF
        FfiReasoningEffort.LOW -> ReasoningEffort.LOW
        FfiReasoningEffort.MEDIUM -> ReasoningEffort.MEDIUM
        FfiReasoningEffort.HIGH -> ReasoningEffort.HIGH
        FfiReasoningEffort.XHIGH -> ReasoningEffort.XHIGH
        FfiReasoningEffort.MAX -> ReasoningEffort.MAX
        FfiReasoningEffort.ULTRA -> ReasoningEffort.ULTRA
    }

    fun toPushPreferences(ffi: FfiPushPreferences): PushPreferences = PushPreferences(
        enabled = ffi.enabled,
        notifyPermissionRequired = ffi.notifyPermissionRequired,
        notifyTurnCompleted = ffi.notifyTurnCompleted,
        notifyAgentError = ffi.notifyAgentError,
        notifyGoalFinished = ffi.notifyGoalFinished,
        notifyTimerFired = ffi.notifyTimerFired,
        includeMessagePreview = ffi.includeMessagePreview,
        quietHoursEnabled = ffi.quietHoursEnabled,
        quietStartHour = ffi.quietStartHour,
        quietEndHour = ffi.quietEndHour,
        pushGatewayUrl = ffi.pushGatewayUrl,
        hasGatewayAuthToken = ffi.hasGatewayAuthToken,
    )
}
