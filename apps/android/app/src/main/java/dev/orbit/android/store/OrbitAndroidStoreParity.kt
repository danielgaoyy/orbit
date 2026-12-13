package dev.orbit.android.store

import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.orbit_ffi_uniffi.FfiActiveTurnBehavior
import uniffi.orbit_ffi_uniffi.FfiAgentStagePrependDelta
import uniffi.orbit_ffi_uniffi.FfiAgentStagePrependRequest
import uniffi.orbit_ffi_uniffi.FfiContextOccupancyBreakdown
import uniffi.orbit_ffi_uniffi.FfiControlOperationStatus
import uniffi.orbit_ffi_uniffi.FfiCreateWorkspaceV2Request
import uniffi.orbit_ffi_uniffi.FfiExternalMcpServerRecord
import uniffi.orbit_ffi_uniffi.FfiGitReview
import uniffi.orbit_ffi_uniffi.FfiHighlightWorkspaceCodeRequest
import uniffi.orbit_ffi_uniffi.FfiHighlightedCode
import uniffi.orbit_ffi_uniffi.FfiInstalledPlugin
import uniffi.orbit_ffi_uniffi.FfiManagedSkillRecord
import uniffi.orbit_ffi_uniffi.FfiMemoryCategory
import uniffi.orbit_ffi_uniffi.FfiMemoryStatus
import uniffi.orbit_ffi_uniffi.FfiPersonalAgentActivityEntry
import uniffi.orbit_ffi_uniffi.FfiPersonalAgentBriefing
import uniffi.orbit_ffi_uniffi.FfiPrimaryRouterSelection
import uniffi.orbit_ffi_uniffi.FfiProjectMemoryItem
import uniffi.orbit_ffi_uniffi.FfiPromptBadge
import uniffi.orbit_ffi_uniffi.FfiReadWorkspaceFileRequest
import uniffi.orbit_ffi_uniffi.FfiReasoningEffort
import uniffi.orbit_ffi_uniffi.FfiRewindPreview
import uniffi.orbit_ffi_uniffi.FfiSandboxPolicy
import uniffi.orbit_ffi_uniffi.FfiSendPromptWithBehaviorRequest
import uniffi.orbit_ffi_uniffi.FfiSessionMode
import uniffi.orbit_ffi_uniffi.FfiStageTurn
import uniffi.orbit_ffi_uniffi.FfiTerminalScreenDelta
import uniffi.orbit_ffi_uniffi.FfiUpdateAgentRequest
import uniffi.orbit_ffi_uniffi.FfiUpdateScheduleRequest
import uniffi.orbit_ffi_uniffi.FfiUpdateWorkspaceBoardCasRequest
import uniffi.orbit_ffi_uniffi.FfiUsageInsightsSnapshot
import uniffi.orbit_ffi_uniffi.FfiWorkspaceBoardUpdateOutcome
import uniffi.orbit_ffi_uniffi.FfiWorkspaceFile
import uniffi.orbit_ffi_uniffi.FfiWorkspaceIsolation
import uniffi.orbit_ffi_uniffi.FfiWorkspaceScriptInfo
import uniffi.orbit_ffi_uniffi.FfiWorktreeCreateMode
import uniffi.orbit_ffi_uniffi.GitMutationOutcome
import uniffi.orbit_ffi_uniffi.GitPushResult
import uniffi.orbit_ffi_uniffi.OrbitMobileCore

// ---------------------------------------------------------------------------
// Scoped Host Request Guard (H-47)
// ---------------------------------------------------------------------------

/**
 * Immutable `(hostId, hostEpoch)` token captured when dispatching an async host-scoped RPC
 * so late responses after a host switch (`h1 -> h2 -> h1`) never leak stale state or toasts.
 */
data class OrbitHostRequestScope(
    val hostId: String,
    val hostEpoch: Long,
    val requiresSelectedHostMatch: Boolean = true,
)

/** Result of a host-scoped asynchronous store bridge operation. */
sealed interface OrbitScopedOutcome<out T> {
    data class Success<T>(val value: T) : OrbitScopedOutcome<T>
    data object Stale : OrbitScopedOutcome<Nothing>
    data class Failure(val message: String) : OrbitScopedOutcome<Nothing>

    fun getOrNull(): T? = (this as? Success)?.value
    fun errorOrNull(): String? = (this as? Failure)?.message
    val isStale: Boolean get() = this is Stale
}

// ---------------------------------------------------------------------------
// Scoped Guard Helpers
// ---------------------------------------------------------------------------

private val highlightDispatcher = Dispatchers.Default.limitedParallelism(2)

private fun captureHostScopeFromSnapshot(
    snap: OrbitUiState,
    hostId: String?,
): OrbitHostRequestScope? {
    val explicit = hostId?.trim()
    val usesSelected = explicit.isNullOrEmpty()
    val resolved = if (usesSelected) {
        snap.selectedHostId?.trim().orEmpty()
    } else {
        explicit.orEmpty()
    }
    if (resolved.isEmpty()) return null
    return OrbitHostRequestScope(
        hostId = resolved,
        hostEpoch = snap.hostSelectionEpoch,
        requiresSelectedHostMatch = usesSelected,
    )
}

/** Captures the current `(hostId, hostSelectionEpoch)` pair atomically for safe async response guarding. */
fun OrbitAndroidStore.captureHostScope(hostId: String? = null): OrbitHostRequestScope? =
    captureHostScopeFromSnapshot(state.value, hostId)

/** Returns `true` iff the store has not switched hosts since `scope` was captured. */
fun OrbitAndroidStore.isScopeCurrent(scope: OrbitHostRequestScope): Boolean {
    val snap = state.value
    if (snap.hostSelectionEpoch != scope.hostEpoch) return false
    if (scope.requiresSelectedHostMatch) {
        return snap.selectedHostId?.trim() == scope.hostId
    }
    return true
}

/**
 * Resolves the target working directory for a host-scoped call without leaking the selected
 * host's `activeCwd` when the caller explicitly targets a different host.
 */
internal fun resolveScopedHostCwd(
    selectedHostId: String?,
    activeCwd: String,
    hostId: String?,
    cwd: String?,
): String? {
    if (!cwd.isNullOrBlank()) return cwd
    val target = hostId?.trim()
    val selected = selectedHostId?.trim()
    if (target.isNullOrEmpty() || target == selected) {
        return activeCwd.takeIf { it.isNotBlank() }
    }
    return null
}

private fun resolveHostCwdFromSnapshot(
    snap: OrbitUiState,
    hostId: String?,
    cwd: String?,
): Pair<String?, String?> {
    val resolved = resolveScopedHostCwd(
        selectedHostId = snap.selectedHostId,
        activeCwd = snap.activeCwd,
        hostId = hostId,
        cwd = cwd,
    )
    if (resolved != null) return resolved to null
    val target = hostId?.trim()
    val selected = snap.selectedHostId?.trim()
    val message = if (!target.isNullOrEmpty() && target != selected) {
        "Working directory is required for non-selected host"
    } else {
        "Working directory is required"
    }
    return null to message
}

/** Runs a blocking UniFFI core call on `Dispatchers.IO` while guarding against host switches. */
suspend fun <T> OrbitAndroidStore.runScopedCoreRpc(
    hostId: String? = null,
    fallbackError: String = "Operation failed",
    operation: (OrbitMobileCore, String) -> T,
): OrbitScopedOutcome<T> {
    val preScope = captureHostScope(hostId)
    val activeCore = core ?: coreReady.await()
        ?: return OrbitScopedOutcome.Failure("Orbit core is not ready")
    val scope = if (preScope != null) {
        if (!isScopeCurrent(preScope)) return OrbitScopedOutcome.Stale
        preScope
    } else {
        captureHostScope(hostId) ?: return OrbitScopedOutcome.Failure("No host selected")
    }
    return try {
        withContext<OrbitScopedOutcome<T>>(Dispatchers.IO) {
            if (!isScopeCurrent(scope)) return@withContext OrbitScopedOutcome.Stale
            val result = operation(activeCore, scope.hostId)
            if (!isScopeCurrent(scope)) OrbitScopedOutcome.Stale else OrbitScopedOutcome.Success(result)
        }
    } catch (ce: CancellationException) {
        throw ce
    } catch (t: Throwable) {
        if (!isScopeCurrent(scope)) {
            OrbitScopedOutcome.Stale
        } else {
            OrbitScopedOutcome.Failure(extractErrorMessage(t, fallbackError))
        }
    }
}

/**
 * Atomically captures `(hostScope, resolvedCwd)` from a single `state.value` snapshot prior to
 * suspending on `coreReady.await()`, preventing TOCTOU races that could send Host A's `cwd` to Host B.
 */
private suspend fun <T> OrbitAndroidStore.runScopedCoreCwdRpc(
    hostId: String? = null,
    cwd: String? = null,
    fallbackError: String = "Operation failed",
    operation: (OrbitMobileCore, String, String) -> T,
): OrbitScopedOutcome<T> {
    val snap = state.value
    val scope = captureHostScopeFromSnapshot(snap, hostId)
        ?: return OrbitScopedOutcome.Failure("No host selected")
    val (resolvedCwd, cwdError) = resolveHostCwdFromSnapshot(snap, hostId, cwd)
    if (resolvedCwd == null) {
        return OrbitScopedOutcome.Failure(cwdError ?: "Working directory is required")
    }
    val activeCore = core ?: coreReady.await()
        ?: return OrbitScopedOutcome.Failure("Orbit core is not ready")
    if (!isScopeCurrent(scope)) return OrbitScopedOutcome.Stale
    return try {
        withContext<OrbitScopedOutcome<T>>(Dispatchers.IO) {
            if (!isScopeCurrent(scope)) return@withContext OrbitScopedOutcome.Stale
            val result = operation(activeCore, scope.hostId, resolvedCwd)
            if (!isScopeCurrent(scope)) OrbitScopedOutcome.Stale else OrbitScopedOutcome.Success(result)
        }
    } catch (ce: CancellationException) {
        throw ce
    } catch (t: Throwable) {
        if (!isScopeCurrent(scope)) {
            OrbitScopedOutcome.Stale
        } else {
            OrbitScopedOutcome.Failure(extractErrorMessage(t, fallbackError))
        }
    }
}

// ---------------------------------------------------------------------------
// Group 1: Stage & Composer (9 + 1 Helper)
// ---------------------------------------------------------------------------

suspend fun OrbitAndroidStore.fetchStagePrependDelta(
    req: FfiAgentStagePrependRequest,
): FfiAgentStagePrependDelta? {
    val activeCore = core ?: coreReady.await() ?: return null
    return withContext(Dispatchers.IO) {
        activeCore.agentStagePrependDelta(req = req)
    }
}

suspend fun OrbitAndroidStore.fetchStageTurnsSlice(
    hostId: String,
    agentId: String,
    startTurnIndex: UInt,
    count: UInt,
): List<FfiStageTurn> {
    val activeCore = core ?: coreReady.await() ?: return emptyList()
    return withContext(Dispatchers.IO) {
        activeCore.agentStageTurnsSlice(
            hostId = hostId,
            agentId = agentId,
            startTurnIndex = startTurnIndex,
            count = count,
        )
    }
}

suspend fun OrbitAndroidStore.fetchContextOccupancy(
    hostId: String? = null,
    agentId: String,
): OrbitScopedOutcome<FfiContextOccupancyBreakdown> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to load context occupancy",
) { activeCore, hid ->
    activeCore.getContextOccupancy(hostId = hid, agentId = agentId)
}

suspend fun OrbitAndroidStore.compactAgentContextScoped(
    hostId: String? = null,
    agentId: String,
): OrbitScopedOutcome<Unit> {
    var compactedHostId: String? = null
    val outcome = runScopedCoreRpc(
        hostId = hostId,
        fallbackError = "Failed to compact context",
    ) { activeCore, hid ->
        compactedHostId = hid
        activeCore.compactAgentContext(hostId = hid, agentId = agentId)
    }
    if (outcome is OrbitScopedOutcome.Success) {
        invalidateContextOccupancy(hostId = compactedHostId, agentId = agentId, clearCached = true)
    }
    return outcome
}

suspend fun OrbitAndroidStore.sendPromptWithBehavior(
    hostId: String? = null,
    agentId: String,
    prompt: String,
    displayPrompt: String? = null,
    badges: List<FfiPromptBadge> = emptyList(),
    behavior: FfiActiveTurnBehavior,
    messageId: String? = null,
): OrbitScopedOutcome<Unit> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to send prompt",
) { activeCore, hid ->
    activeCore.sendPromptWithBehavior(
        req = FfiSendPromptWithBehaviorRequest(
            hostId = hid,
            agentId = agentId,
            prompt = prompt,
            displayPrompt = displayPrompt,
            badges = badges,
            behavior = behavior,
            messageId = messageId,
        ),
    )
}

suspend fun OrbitAndroidStore.previewRewindAgent(
    hostId: String? = null,
    agentId: String,
    toSeq: ULong,
): OrbitScopedOutcome<FfiRewindPreview> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to preview rewind",
) { activeCore, hid ->
    activeCore.previewRewindAgent(hostId = hid, agentId = agentId, toSeq = toSeq)
}

suspend fun OrbitAndroidStore.loadLocalComposerDraft(draftKey: String): String? {
    val activeCore = core ?: coreReady.await() ?: return null
    return withContext(localDraftDispatcher) {
        activeCore.getComposerDraft(draftKey = draftKey)
    }
}

suspend fun OrbitAndroidStore.saveLocalComposerDraft(draftKey: String, draftJson: String) {
    val activeCore = core ?: coreReady.await() ?: return
    withContext(localDraftDispatcher) {
        activeCore.setComposerDraft(draftKey = draftKey, draftJson = draftJson)
    }
}

suspend fun OrbitAndroidStore.deleteLocalComposerDraft(draftKey: String) {
    val activeCore = core ?: coreReady.await() ?: return
    withContext(localDraftDispatcher) {
        activeCore.deleteComposerDraft(draftKey = draftKey)
    }
}

fun OrbitAndroidStore.markAgentReadOnCore(hostId: String, agentId: String) {
    val cleanHost = hostId.trim()
    val cleanAgent = agentId.trim()
    if (cleanHost.isEmpty() || cleanAgent.isEmpty()) return
    viewModelScope.launch(Dispatchers.IO) {
        val activeCore = core ?: coreReady.await() ?: return@launch
        try {
            activeCore.markAgentRead(hostId = cleanHost, agentId = cleanAgent)
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Throwable) {
            // Best-effort read marker; ignore transient core errors.
        }
    }
}

// ---------------------------------------------------------------------------
// Group 2: Personal Agent & Workspace v2 / Dev Scripts (9 + 1 Helper)
// ---------------------------------------------------------------------------

suspend fun OrbitAndroidStore.fetchPersonalAgentBriefing(
    primaryRouterHostId: String? = null,
): FfiPersonalAgentBriefing? {
    val activeCore = core ?: coreReady.await() ?: return null
    return withContext(Dispatchers.IO) {
        val resolvedHostId = primaryRouterHostId?.takeIf { it.isNotBlank() }
            ?: runCatching { activeCore.getPrimaryRouterSelection()?.hostId }.getOrNull()
        activeCore.personalAgentBriefing(primaryRouterHostId = resolvedHostId)
    }
}

suspend fun OrbitAndroidStore.getPrimaryRouterSelection(): FfiPrimaryRouterSelection? {
    val activeCore = core ?: coreReady.await() ?: return null
    return withContext(Dispatchers.IO) {
        runCatching { activeCore.getPrimaryRouterSelection() }.getOrNull()
    }
}

suspend fun OrbitAndroidStore.setPrimaryRouterSelection(
    hostId: String?,
    agentId: String? = null,
): FfiPrimaryRouterSelection? {
    val activeCore = core ?: coreReady.await() ?: return null
    val selection = hostId?.trim()?.takeIf { it.isNotEmpty() }?.let { cleanHost ->
        FfiPrimaryRouterSelection(
            hostId = cleanHost,
            agentId = agentId,
            updatedAtMs = System.currentTimeMillis().coerceAtLeast(0L).toULong(),
        )
    }
    return withContext(Dispatchers.IO) {
        runCatching { activeCore.setPrimaryRouterSelection(selection) }.getOrNull()
    }
}

suspend fun OrbitAndroidStore.fetchScopedAgentStage(
    hostId: String,
    agentId: String,
    open: Boolean = false,
): uniffi.orbit_ffi_uniffi.FfiAgentStage? {
    val cleanHost = hostId.trim()
    val cleanAgent = agentId.trim()
    if (cleanHost.isEmpty() || cleanAgent.isEmpty()) return null
    val activeCore = core ?: coreReady.await() ?: return null
    return withContext(Dispatchers.IO) {
        runCatching {
            if (open) {
                activeCore.openAgentTimeline(cleanHost, cleanAgent)
            }
            activeCore.agentStage(cleanHost, cleanAgent)
        }.getOrNull()
    }
}

suspend fun OrbitAndroidStore.fetchProviderSubagentTurns(
    hostId: String,
    parentAgentId: String,
    subagentId: String,
    fallbackPrompt: String? = null,
    open: Boolean = false,
): List<FfiStageTurn> {
    val cleanHost = hostId.trim()
    val cleanParent = parentAgentId.trim()
    val cleanSub = subagentId.trim()
    if (cleanHost.isEmpty() || cleanParent.isEmpty() || cleanSub.isEmpty()) return emptyList()
    val activeCore = core ?: coreReady.await() ?: return emptyList()
    return withContext(Dispatchers.IO) {
        runCatching {
            if (open) {
                activeCore.openProviderSubagentTimeline(cleanHost, cleanParent, cleanSub)
            }
            activeCore.providerSubagentTurns(
                hostId = cleanHost,
                parentAgentId = cleanParent,
                subagentId = cleanSub,
                fallbackPrompt = fallbackPrompt?.trim()?.takeIf { it.isNotEmpty() },
            )
        }.getOrNull().orEmpty()
    }
}

suspend fun OrbitAndroidStore.fetchPersonalAgentActivity(
    hostId: String? = null,
    limit: UInt = 50u,
    sinceMs: Long? = null,
): OrbitScopedOutcome<List<FfiPersonalAgentActivityEntry>> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to load Personal Agent activity",
) { activeCore, hid ->
    activeCore.listPersonalAgentActivity(hostId = hid, limit = limit, sinceMs = sinceMs)
}

suspend fun OrbitAndroidStore.createWorkspaceV2(
    hostId: String? = null,
    sourceCwd: String,
    title: String? = null,
    isolation: FfiWorkspaceIsolation = FfiWorkspaceIsolation.LOCAL,
    worktreeMode: FfiWorktreeCreateMode = FfiWorktreeCreateMode.BRANCH_OFF,
    worktreeBranch: String? = null,
    baseRef: String? = null,
    prNumber: UInt? = null,
): OrbitScopedOutcome<Unit> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to create workspace",
) { activeCore, hid ->
    activeCore.createWorkspaceV2(
        req = FfiCreateWorkspaceV2Request(
            hostId = hid,
            sourceCwd = sourceCwd,
            title = title,
            isolation = isolation,
            worktreeMode = worktreeMode,
            worktreeBranch = worktreeBranch,
            baseRef = baseRef,
            prNumber = prNumber,
        ),
    )
}

suspend fun OrbitAndroidStore.archiveWorkspaceV2(
    hostId: String? = null,
    workspaceId: String,
    keepAgentsUnclassified: Boolean = true,
): OrbitScopedOutcome<Unit> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to archive workspace",
) { activeCore, hid ->
    activeCore.archiveWorkspaceV2(
        hostId = hid,
        workspaceId = workspaceId,
        keepAgentsUnclassified = keepAgentsUnclassified,
    )
}

suspend fun OrbitAndroidStore.unarchiveWorkspace(
    hostId: String? = null,
    workspaceId: String,
): OrbitScopedOutcome<Unit> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to restore workspace",
) { activeCore, hid ->
    activeCore.unarchiveWorkspace(hostId = hid, workspaceId = workspaceId)
}

suspend fun OrbitAndroidStore.renameWorkspaceConfirmed(
    hostId: String? = null,
    workspaceId: String,
    title: String,
): OrbitScopedOutcome<Unit> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to rename workspace",
) { activeCore, hid ->
    activeCore.renameWorkspaceConfirmed(hostId = hid, workspaceId = workspaceId, title = title)
}

suspend fun OrbitAndroidStore.requestWorkspaceScripts(
    hostId: String? = null,
    workspaceId: String,
): OrbitScopedOutcome<Unit> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to request workspace scripts",
) { activeCore, hid ->
    activeCore.requestWorkspaceScripts(hostId = hid, workspaceId = workspaceId)
}

suspend fun OrbitAndroidStore.startWorkspaceScript(
    hostId: String? = null,
    workspaceId: String,
    scriptName: String,
): OrbitScopedOutcome<Unit> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to start script",
) { activeCore, hid ->
    activeCore.startWorkspaceScript(
        hostId = hid,
        workspaceId = workspaceId,
        scriptName = scriptName,
    )
}

suspend fun OrbitAndroidStore.stopWorkspaceScript(
    hostId: String? = null,
    workspaceId: String,
    scriptName: String,
): OrbitScopedOutcome<Unit> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to stop script",
) { activeCore, hid ->
    activeCore.stopWorkspaceScript(
        hostId = hid,
        workspaceId = workspaceId,
        scriptName = scriptName,
    )
}

fun OrbitAndroidStore.workspaceScripts(
    workspaceId: String,
    hostId: String? = null,
): List<FfiWorkspaceScriptInfo> {
    val snap = state.value
    val targetHost = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: snap.selectedHostId?.trim()
    val detail = snap.detailForHost(targetHost) ?: return emptyList()
    return detail.workspaceScripts?.get(workspaceId).orEmpty()
}

// ---------------------------------------------------------------------------
// Group 3: Tools (Files / Git / Terminal / Board / Automations) (7 + 2 Helpers)
// ---------------------------------------------------------------------------

suspend fun OrbitAndroidStore.readWorkspaceFileChunk(
    hostId: String? = null,
    cwd: String? = null,
    path: String,
    offsetBytes: ULong? = null,
    maxBytes: ULong? = null,
    expectedEtag: String? = null,
): OrbitScopedOutcome<FfiWorkspaceFile> = runScopedCoreCwdRpc(
    hostId = hostId,
    cwd = cwd,
    fallbackError = "Failed to read file",
) { activeCore, hid, resolvedCwd ->
    activeCore.readWorkspaceFileRequest(
        req = FfiReadWorkspaceFileRequest(
            hostId = hid,
            cwd = resolvedCwd,
            path = path,
            offsetBytes = offsetBytes,
            maxBytes = maxBytes,
            expectedEtag = expectedEtag,
        ),
    )
}

suspend fun OrbitAndroidStore.highlightWorkspaceCode(
    language: String,
    code: String,
    maxLines: UInt? = null,
    plainLineNumbers: List<UInt> = emptyList(),
): FfiHighlightedCode? {
    val activeCore = core ?: coreReady.await() ?: return null
    return withContext(highlightDispatcher) {
        activeCore.highlightWorkspaceCode(
            req = FfiHighlightWorkspaceCodeRequest(
                language = language,
                code = code,
                maxLines = maxLines,
                plainLineNumbers = plainLineNumbers,
            ),
        )
    }
}

suspend fun OrbitAndroidStore.gitPush(
    hostId: String? = null,
    cwd: String? = null,
    remote: String? = null,
    branch: String? = null,
    setUpstream: Boolean = false,
): OrbitScopedOutcome<GitPushResult> = runScopedCoreCwdRpc(
    hostId = hostId,
    cwd = cwd,
    fallbackError = "Failed to push changes",
) { activeCore, hid, resolvedCwd ->
    activeCore.gitPush(
        hostId = hid,
        cwd = resolvedCwd,
        remote = remote,
        branch = branch,
        setUpstream = setUpstream,
    )
}

suspend fun OrbitAndroidStore.gitDiscardFiles(
    hostId: String? = null,
    cwd: String? = null,
    paths: List<String>,
    includeUntracked: Boolean = false,
): OrbitScopedOutcome<GitMutationOutcome> = runScopedCoreCwdRpc(
    hostId = hostId,
    cwd = cwd,
    fallbackError = "Failed to discard changes",
) { activeCore, hid, resolvedCwd ->
    activeCore.gitDiscardFiles(
        hostId = hid,
        cwd = resolvedCwd,
        paths = paths,
        includeUntracked = includeUntracked,
    )
}

suspend fun OrbitAndroidStore.fetchGitReviewForMode(
    hostId: String? = null,
    cwd: String? = null,
    path: String? = null,
    staged: Boolean,
): OrbitScopedOutcome<FfiGitReview> = runScopedCoreCwdRpc(
    hostId = hostId,
    cwd = cwd,
    fallbackError = "Failed to load git diff",
) { activeCore, hid, resolvedCwd ->
    activeCore.gitReviewForMode(
        hostId = hid,
        cwd = resolvedCwd,
        path = path,
        staged = staged,
    )
}

fun OrbitAndroidStore.startTerminalInSlot(
    hostId: String? = null,
    cwd: String? = null,
    cols: UShort,
    rows: UShort,
    slot: UByte,
) {
    val snap = state.value
    val scope = captureHostScopeFromSnapshot(snap, hostId) ?: return
    val resolvedCwd = resolveScopedHostCwd(
        selectedHostId = snap.selectedHostId,
        activeCwd = snap.activeCwd,
        hostId = hostId,
        cwd = cwd,
    ) ?: return
    viewModelScope.launch(Dispatchers.IO) {
        val activeCore = core ?: coreReady.await() ?: return@launch
        if (!isScopeCurrent(scope)) return@launch
        try {
            activeCore.startTerminalSlot(
                hostId = scope.hostId,
                cwd = resolvedCwd,
                cols = cols,
                rows = rows,
                slot = slot,
            )
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Throwable) {
            // Best-effort terminal slot launch; errors surface via terminal stream state.
        }
    }
}

suspend fun OrbitAndroidStore.fetchTerminalScreenDelta(
    hostId: String? = null,
    slot: UByte,
    sinceRevision: ULong,
): OrbitScopedOutcome<FfiTerminalScreenDelta?> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to read terminal delta",
) { activeCore, hid ->
    activeCore.terminalScreenDeltaSlot(
        hostId = hid,
        slot = slot,
        sinceRevision = sinceRevision,
    )
}

suspend fun OrbitAndroidStore.updateWorkspaceBoardCas(
    hostId: String? = null,
    workspaceId: String,
    content: String,
    section: String? = null,
    expectedRevision: ULong? = null,
    updatedBy: String? = null,
): OrbitScopedOutcome<FfiWorkspaceBoardUpdateOutcome> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to save workspace board",
) { activeCore, hid ->
    activeCore.updateWorkspaceBoardCas(
        req = FfiUpdateWorkspaceBoardCasRequest(
            hostId = hid,
            workspaceId = workspaceId,
            content = content,
            section = section,
            expectedRevision = expectedRevision,
            updatedBy = updatedBy,
        ),
    )
}

suspend fun OrbitAndroidStore.updateSchedule(
    hostId: String? = null,
    scheduleId: String,
    name: String? = null,
    cronExpr: String? = null,
    timezone: String? = null,
    prompt: String? = null,
    maxRuns: UInt? = null,
    archiveOnFinish: Boolean? = null,
): OrbitScopedOutcome<Unit> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to update schedule",
) { activeCore, hid ->
    activeCore.updateSchedule(
        req = FfiUpdateScheduleRequest(
            hostId = hid,
            scheduleId = scheduleId,
            name = name,
            cronExpr = cronExpr,
            timezone = timezone,
            prompt = prompt,
            maxRuns = maxRuns,
            archiveOnFinish = archiveOnFinish,
        ),
    )
}

// ---------------------------------------------------------------------------
// Group 4: Settings Tier-2 (12)
// ---------------------------------------------------------------------------

suspend fun OrbitAndroidStore.fetchSandboxConfig(
    hostId: String? = null,
): OrbitScopedOutcome<FfiSandboxPolicy?> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to load sandbox config",
) { activeCore, hid ->
    activeCore.getSandboxConfig(hostId = hid)
}

suspend fun OrbitAndroidStore.fetchUsageInsights(
    hostId: String? = null,
    days: UInt = 30u,
): OrbitScopedOutcome<FfiUsageInsightsSnapshot> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to load usage insights",
) { activeCore, hid ->
    activeCore.getUsageInsights(hostId = hid, days = days)
}

suspend fun OrbitAndroidStore.fetchControlOperationStatus(
    hostId: String? = null,
    opId: String,
): OrbitScopedOutcome<FfiControlOperationStatus> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to check control operation status",
) { activeCore, hid ->
    activeCore.getControlOperationStatus(hostId = hid, opId = opId)
}

suspend fun OrbitAndroidStore.fetchManagedSkills(
    hostId: String? = null,
    cwd: String? = null,
): OrbitScopedOutcome<List<FfiManagedSkillRecord>> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to load managed skills",
) { activeCore, hid ->
    activeCore.listManagedSkills(hostId = hid, cwd = cwd)
}

suspend fun OrbitAndroidStore.fetchExternalMcpServers(
    hostId: String? = null,
    cwd: String? = null,
): OrbitScopedOutcome<List<FfiExternalMcpServerRecord>> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to load MCP servers",
) { activeCore, hid ->
    activeCore.listExternalMcpServers(hostId = hid, cwd = cwd)
}

suspend fun OrbitAndroidStore.toggleExternalMcpServer(
    hostId: String? = null,
    serverId: String,
    enabled: Boolean,
    cwd: String? = null,
): OrbitScopedOutcome<List<FfiExternalMcpServerRecord>> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to toggle MCP server",
) { activeCore, hid ->
    activeCore.toggleExternalMcpServer(
        hostId = hid,
        serverId = serverId,
        enabled = enabled,
        cwd = cwd,
    )
}

suspend fun OrbitAndroidStore.fetchPlugins(
    hostId: String? = null,
): OrbitScopedOutcome<List<FfiInstalledPlugin>> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to load plugins",
) { activeCore, hid ->
    activeCore.listPlugins(hostId = hid)
}

suspend fun OrbitAndroidStore.setPluginEnabled(
    hostId: String? = null,
    pluginId: String,
    enabled: Boolean,
): OrbitScopedOutcome<Unit> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to update plugin",
) { activeCore, hid ->
    activeCore.setPluginEnabled(hostId = hid, pluginId = pluginId, enabled = enabled)
}

suspend fun OrbitAndroidStore.fetchProjectMemories(
    hostId: String? = null,
    cwd: String? = null,
    status: FfiMemoryStatus? = null,
    category: FfiMemoryCategory? = null,
    query: String? = null,
    limit: UInt? = null,
): OrbitScopedOutcome<List<FfiProjectMemoryItem>> = runScopedCoreCwdRpc(
    hostId = hostId,
    cwd = cwd,
    fallbackError = "Failed to load project memories",
) { activeCore, hid, resolvedCwd ->
    activeCore.listProjectMemories(
        hostId = hid,
        cwd = resolvedCwd,
        status = status,
        category = category,
        query = query,
        limit = limit,
    )
}

suspend fun OrbitAndroidStore.confirmProjectMemory(
    hostId: String? = null,
    cwd: String? = null,
    memoryId: String,
): OrbitScopedOutcome<FfiProjectMemoryItem> = runScopedCoreCwdRpc(
    hostId = hostId,
    cwd = cwd,
    fallbackError = "Failed to confirm project memory",
) { activeCore, hid, resolvedCwd ->
    activeCore.confirmProjectMemory(
        hostId = hid,
        cwd = resolvedCwd,
        memoryId = memoryId,
    )
}

suspend fun OrbitAndroidStore.deleteProjectMemory(
    hostId: String? = null,
    cwd: String? = null,
    memoryId: String,
): OrbitScopedOutcome<Boolean> = runScopedCoreCwdRpc(
    hostId = hostId,
    cwd = cwd,
    fallbackError = "Failed to delete project memory",
) { activeCore, hid, resolvedCwd ->
    activeCore.deleteProjectMemory(
        hostId = hid,
        cwd = resolvedCwd,
        memoryId = memoryId,
    )
}

suspend fun OrbitAndroidStore.exportHostPairingUri(
    hostId: String? = null,
): OrbitScopedOutcome<String> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to export pairing URI",
) { activeCore, hid ->
    activeCore.exportHostPairingUri(hostId = hid)
}

// ---------------------------------------------------------------------------
// Group 5: Generalized Agent Update (1)
// ---------------------------------------------------------------------------

suspend fun OrbitAndroidStore.updateAgentFull(
    hostId: String? = null,
    agentId: String,
    title: String? = null,
    model: String? = null,
    effort: FfiReasoningEffort? = null,
    fastMode: Boolean? = null,
    mode: FfiSessionMode? = null,
    labels: Map<String, String>? = null,
    handle: String? = null,
): OrbitScopedOutcome<Unit> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to update agent",
) { activeCore, hid ->
    activeCore.updateAgent(
        req = FfiUpdateAgentRequest(
            hostId = hid,
            agentId = agentId,
            title = title,
            model = model,
            effort = effort,
            fastMode = fastMode,
            mode = mode,
            labels = labels,
            handle = handle,
        ),
    )
}

// ---------------------------------------------------------------------------
// Group 6: CLI Harness Updates, Live Model Refresh & Recommended Task Routing
// ---------------------------------------------------------------------------

data class OrbitCliHarnessStatus(
    val harnessId: String,
    val provider: String?,
    val acpAgentId: String?,
    val displayName: String,
    val binaryName: String,
    val installed: Boolean,
    val executablePath: String?,
    val installedVersion: String?,
    val updateMethod: String,
    val canUpdate: Boolean,
    val updateCommandPreview: String?,
)

data class OrbitCliHarnessUpdateItemResult(
    val harnessId: String,
    val displayName: String,
    val status: String,
    val previousVersion: String?,
    val newVersion: String?,
    val summary: String?,
    val error: String?,
)

data class OrbitCliHarnessUpdateReport(
    val results: List<OrbitCliHarnessUpdateItemResult>,
    val upgradedCount: Int,
    val upToDateCount: Int,
    val failedCount: Int,
    val skippedCount: Int,
    val modelsRefreshed: Boolean,
)

data class OrbitRecommendedRoutingSourceInfo(
    val source: String,
    val revision: String,
    val manifestUpdatedAt: String?,
    val fetchedAt: String?,
    val sourceUrl: String?,
)

data class OrbitEffectiveTaskRoute(
    val role: String,
    val roleLabel: String,
    val resolvedProvider: String?,
    val resolvedModel: String?,
    val effort: String?,
)

data class OrbitTaskRoutingSnapshot(
    val effectiveRoutes: List<OrbitEffectiveTaskRoute>,
    val readyProviderCount: Int,
    val distinctFamilyCount: Int,
    val recommendedSource: OrbitRecommendedRoutingSourceInfo?,
)

private fun org.json.JSONObject.optNullableString(key: String): String? =
    if (isNull(key)) null else optString(key, "").takeIf { it.isNotBlank() }

private fun parseCliHarnessesJson(raw: String): List<OrbitCliHarnessStatus> {
    val arr = org.json.JSONArray(raw)
    val out = ArrayList<OrbitCliHarnessStatus>(arr.length())
    for (i in 0 until arr.length()) {
        val obj = arr.optJSONObject(i) ?: continue
        out.add(
            OrbitCliHarnessStatus(
                harnessId = obj.optString("harness_id", ""),
                provider = obj.optNullableString("provider"),
                acpAgentId = obj.optNullableString("acp_agent_id"),
                displayName = obj.optString("display_name", ""),
                binaryName = obj.optString("binary_name", ""),
                installed = obj.optBoolean("installed", false),
                executablePath = obj.optNullableString("executable_path"),
                installedVersion = obj.optNullableString("installed_version"),
                updateMethod = obj.optString("update_method", "unsupported"),
                canUpdate = obj.optBoolean("can_update", false),
                updateCommandPreview = obj.optNullableString("update_command_preview"),
            ),
        )
    }
    return out
}

private fun parseCliHarnessUpdateReportJson(raw: String): OrbitCliHarnessUpdateReport {
    val obj = org.json.JSONObject(raw)
    val arr = obj.optJSONArray("results") ?: org.json.JSONArray()
    val items = ArrayList<OrbitCliHarnessUpdateItemResult>(arr.length())
    for (i in 0 until arr.length()) {
        val item = arr.optJSONObject(i) ?: continue
        items.add(
            OrbitCliHarnessUpdateItemResult(
                harnessId = item.optString("harness_id", ""),
                displayName = item.optString("display_name", ""),
                status = item.optString("status", "failed"),
                previousVersion = item.optNullableString("previous_version"),
                newVersion = item.optNullableString("new_version"),
                summary = item.optNullableString("summary"),
                error = item.optNullableString("error"),
            ),
        )
    }
    return OrbitCliHarnessUpdateReport(
        results = items,
        upgradedCount = obj.optInt("upgraded_count", 0),
        upToDateCount = obj.optInt("up_to_date_count", 0),
        failedCount = obj.optInt("failed_count", 0),
        skippedCount = obj.optInt("skipped_count", 0),
        modelsRefreshed = obj.optBoolean("models_refreshed", false),
    )
}

private fun parseTaskRoutingSnapshotJson(raw: String): OrbitTaskRoutingSnapshot {
    val obj = org.json.JSONObject(raw)
    val routesArr = obj.optJSONArray("effective_routes") ?: org.json.JSONArray()
    val routes = ArrayList<OrbitEffectiveTaskRoute>(routesArr.length())
    for (i in 0 until routesArr.length()) {
        val r = routesArr.optJSONObject(i) ?: continue
        routes.add(
            OrbitEffectiveTaskRoute(
                role = r.optString("role", ""),
                roleLabel = r.optString("role_label", ""),
                resolvedProvider = r.optNullableString("resolved_provider"),
                resolvedModel = r.optNullableString("resolved_model"),
                effort = r.optNullableString("effort"),
            ),
        )
    }
    val srcObj = obj.optJSONObject("recommended_source")
    val src = srcObj?.let {
        OrbitRecommendedRoutingSourceInfo(
            source = it.optString("source", "builtin"),
            revision = it.optString("revision", "builtin"),
            manifestUpdatedAt = it.optNullableString("manifest_updated_at"),
            fetchedAt = it.optNullableString("fetched_at"),
            sourceUrl = it.optNullableString("source_url"),
        )
    }
    return OrbitTaskRoutingSnapshot(
        effectiveRoutes = routes,
        readyProviderCount = obj.optInt("ready_provider_count", 0),
        distinctFamilyCount = obj.optInt("distinct_family_count", 0),
        recommendedSource = src,
    )
}

suspend fun OrbitAndroidStore.listCliHarnesses(
    hostId: String? = null,
    includeAcp: Boolean = true,
): OrbitScopedOutcome<List<OrbitCliHarnessStatus>> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to inspect CLI harnesses",
) { activeCore, hid ->
    parseCliHarnessesJson(activeCore.listCliHarnessesJson(hid, includeAcp))
}

suspend fun OrbitAndroidStore.updateCliHarnesses(
    hostId: String? = null,
    harnessIds: List<String> = emptyList(),
    includeAcp: Boolean = true,
    refreshModels: Boolean = true,
): OrbitScopedOutcome<OrbitCliHarnessUpdateReport> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to update CLI harnesses",
) { activeCore, hid ->
    val idsJson = org.json.JSONArray(harnessIds).toString()
    parseCliHarnessUpdateReportJson(
        activeCore.updateCliHarnessesJson(hid, idsJson, includeAcp, refreshModels),
    )
}

suspend fun OrbitAndroidStore.refreshProviderModelsNow(
    hostId: String? = null,
    forceRefresh: Boolean = true,
): OrbitScopedOutcome<Pair<Int, Int>> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to refresh provider models",
) { activeCore, hid ->
    val arr = org.json.JSONArray(activeCore.refreshProviderModelsNowJson(hid, forceRefresh))
    var totalModels = 0
    for (i in 0 until arr.length()) {
        totalModels += arr.optJSONObject(i)?.optJSONArray("models")?.length() ?: 0
    }
    arr.length() to totalModels
}

suspend fun OrbitAndroidStore.getTaskRoutingSnapshot(
    hostId: String? = null,
): OrbitScopedOutcome<OrbitTaskRoutingSnapshot> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to load task routing policy",
) { activeCore, hid ->
    parseTaskRoutingSnapshotJson(activeCore.getTaskRoutingPolicyJson(hid))
}

suspend fun OrbitAndroidStore.refreshRecommendedTaskRouting(
    hostId: String? = null,
    sourceUrl: String? = null,
    resetCustomOverrides: Boolean = false,
): OrbitScopedOutcome<OrbitTaskRoutingSnapshot> = runScopedCoreRpc(
    hostId = hostId,
    fallbackError = "Failed to pull latest recommended routing config",
) { activeCore, hid ->
    parseTaskRoutingSnapshotJson(
        activeCore.refreshRecommendedTaskRoutingJson(hid, sourceUrl, resetCustomOverrides),
    )
}
