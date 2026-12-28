package dev.orbit.android.store

import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.net.Uri
import android.os.SystemClock
import android.util.LruCache
import androidx.compose.runtime.Immutable
import androidx.core.content.FileProvider
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import dev.orbit.android.BuildConfig
import dev.orbit.android.R
import dev.orbit.android.notifications.ExternalDeepLinkDisposition
import dev.orbit.android.notifications.OrbitDeepLinkAction
import dev.orbit.android.notifications.OrbitDeepLinkSecurityPolicy
import dev.orbit.android.notifications.OrbitFirebaseMessagingBridge
import dev.orbit.android.notifications.OrbitNotificationHelper
import dev.orbit.android.notifications.OrbitPushRouter
import dev.orbit.android.notifications.PendingDeepLinkConfirmation
import dev.orbit.android.notifications.PendingDeepLinkKind
import dev.orbit.android.ui.sheets.SideQuestionEntry
import dev.orbit.android.ui.sheets.SideQuestionStepItem
import dev.orbit.android.ui.sheets.KEY_ACTIVE_TURN_SEND_BEHAVIOR
import dev.orbit.android.ui.sheets.ORBIT_SETTINGS_PREFS_NAME
import dev.orbit.android.ui.sheets.hasSavedDefaultPermissionMode
import dev.orbit.android.ui.sheets.loadSavedDefaultPermissionMode
import dev.orbit.android.ui.sheets.loadSavedDefaultPermissionModeUpdatedAtMs
import dev.orbit.android.ui.sheets.loadSavedSendBehaviorSlug
import dev.orbit.android.ui.sheets.normalizeSendBehaviorSlug
import dev.orbit.android.ui.sheets.saveDefaultPermissionMode
import dev.orbit.android.ui.sheets.saveSendBehaviorSlug
import dev.orbit.android.ui.shell.formatCompactHostLabel
import dev.orbit.android.ui.theme.OrbitAppearanceMode
import kotlinx.coroutines.CancellationException
import org.json.JSONObject
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import uniffi.orbit_ffi_uniffi.ConnectedHostSummary
import uniffi.orbit_ffi_uniffi.ConversationSearchHit
import uniffi.orbit_ffi_uniffi.DagStepSpec
import uniffi.orbit_ffi_uniffi.FfiActiveTurnSendBehavior
import uniffi.orbit_ffi_uniffi.FfiAgentActivityState
import uniffi.orbit_ffi_uniffi.FfiAgentCard
import uniffi.orbit_ffi_uniffi.FfiAgentStage
import uniffi.orbit_ffi_uniffi.FfiAgentStageDelta
import uniffi.orbit_ffi_uniffi.FfiAgentStageDeltaRequest
import uniffi.orbit_ffi_uniffi.FfiAgentStagePrependRequest
import uniffi.orbit_ffi_uniffi.FfiAskSideQuestionRequest
import uniffi.orbit_ffi_uniffi.FfiClientPlatform
import uniffi.orbit_ffi_uniffi.FfiClientProject
import uniffi.orbit_ffi_uniffi.FfiClientUiPreferences
import uniffi.orbit_ffi_uniffi.FfiClientUiPreferencesPatch
import uniffi.orbit_ffi_uniffi.FfiCloudAuthFlowStart
import uniffi.orbit_ffi_uniffi.FfiCloudAuthProvider
import uniffi.orbit_ffi_uniffi.FfiCloudSyncDevicePollStatus
import uniffi.orbit_ffi_uniffi.FfiCloudSyncStatus
import uniffi.orbit_ffi_uniffi.FfiCommandCatalogQuery
import uniffi.orbit_ffi_uniffi.FfiComposePromptRequest
import uniffi.orbit_ffi_uniffi.FfiComposedPrompt
import uniffi.orbit_ffi_uniffi.FfiComposerContextInput
import uniffi.orbit_ffi_uniffi.FfiComposerDraftConfig
import uniffi.orbit_ffi_uniffi.FfiComposerDraftState
import uniffi.orbit_ffi_uniffi.FfiComposerPasteInput
import uniffi.orbit_ffi_uniffi.FfiComposerQuoteInput
import uniffi.orbit_ffi_uniffi.FfiConnectionState
import uniffi.orbit_ffi_uniffi.FfiContextOccupancyBreakdown
import uniffi.orbit_ffi_uniffi.FfiCoreEvent
import uniffi.orbit_ffi_uniffi.FfiCreateScheduleRequest
import uniffi.orbit_ffi_uniffi.FfiScheduleKind
import uniffi.orbit_ffi_uniffi.FfiScheduleStatus
import uniffi.orbit_ffi_uniffi.FfiCreateSessionRequest
import uniffi.orbit_ffi_uniffi.FfiDiagramKind
import uniffi.orbit_ffi_uniffi.FfiDiagramTheme
import uniffi.orbit_ffi_uniffi.FfiExportFormat
import uniffi.orbit_ffi_uniffi.FfiExportOptions
import uniffi.orbit_ffi_uniffi.FfiFastModeSlashAction
import uniffi.orbit_ffi_uniffi.FfiFleetSidebar
import uniffi.orbit_ffi_uniffi.FfiFleetSidebarRequest
import uniffi.orbit_ffi_uniffi.FfiForkAgentRequest
import uniffi.orbit_ffi_uniffi.FfiGitReview
import uniffi.orbit_ffi_uniffi.FfiGoalControlAction
import uniffi.orbit_ffi_uniffi.FfiGoalStatus
import uniffi.orbit_ffi_uniffi.FfiHostCard
import uniffi.orbit_ffi_uniffi.FfiHostDetail
import uniffi.orbit_ffi_uniffi.FfiHostRouteMode
import uniffi.orbit_ffi_uniffi.FfiLaunchpadProject
import uniffi.orbit_ffi_uniffi.FfiMediaUrl
import uniffi.orbit_ffi_uniffi.FfiMentionCandidate
import uniffi.orbit_ffi_uniffi.FfiMentionRankRequest
import uniffi.orbit_ffi_uniffi.FfiModelSelectionRequest
import uniffi.orbit_ffi_uniffi.FfiOrbitException
import uniffi.orbit_ffi_uniffi.FfiPermissionRequestId
import uniffi.orbit_ffi_uniffi.FfiPromptBadge
import uniffi.orbit_ffi_uniffi.FfiProviderKind
import uniffi.orbit_ffi_uniffi.FfiProviderModelCatalog
import uniffi.orbit_ffi_uniffi.FfiProviderModelSpec
import uniffi.orbit_ffi_uniffi.FfiPushDevicesSnapshot
import uniffi.orbit_ffi_uniffi.FfiPushPlatform
import uniffi.orbit_ffi_uniffi.FfiPushRegistrationStatus
import uniffi.orbit_ffi_uniffi.FfiQuestionItem
import uniffi.orbit_ffi_uniffi.FfiReasoningEffort
import uniffi.orbit_ffi_uniffi.FfiRegisterPushDeviceRequest
import uniffi.orbit_ffi_uniffi.FfiRenderDiagramRequest
import uniffi.orbit_ffi_uniffi.FfiRenderDiagramView
import uniffi.orbit_ffi_uniffi.FfiResolveSlashInputRequest
import uniffi.orbit_ffi_uniffi.FfiResolvedModelSelection
import uniffi.orbit_ffi_uniffi.FfiResolvedSlashPlan
import uniffi.orbit_ffi_uniffi.FfiRewindAgentRequest
import uniffi.orbit_ffi_uniffi.FfiScheduleRunRecord
import uniffi.orbit_ffi_uniffi.FfiSendPromptRequest
import uniffi.orbit_ffi_uniffi.FfiSessionMode
import uniffi.orbit_ffi_uniffi.FfiSideQuestionEvent
import uniffi.orbit_ffi_uniffi.FfiSidebarProjectSort
import uniffi.orbit_ffi_uniffi.FfiSidebarThreadFilter
import uniffi.orbit_ffi_uniffi.FfiSlashCommand
import uniffi.orbit_ffi_uniffi.FfiSlashCommandInvocation
import uniffi.orbit_ffi_uniffi.FfiSlashDirective
import uniffi.orbit_ffi_uniffi.FfiSpawnWorkspacePeerRequest
import uniffi.orbit_ffi_uniffi.FfiStepDisplayMode
import uniffi.orbit_ffi_uniffi.FfiTerminalScreen
import uniffi.orbit_ffi_uniffi.FfiThreadPrefSeed
import uniffi.orbit_ffi_uniffi.FfiTimelineItem
import uniffi.orbit_ffi_uniffi.FfiToolCallDetail
import uniffi.orbit_ffi_uniffi.FfiToolStepDescriptor
import uniffi.orbit_ffi_uniffi.FfiUsageInsightsSnapshot
import uniffi.orbit_ffi_uniffi.FfiWorkspaceFile
import uniffi.orbit_ffi_uniffi.GitConflictFile
import uniffi.orbit_ffi_uniffi.GitConflictResolution
import uniffi.orbit_ffi_uniffi.GitPrStatus
import uniffi.orbit_ffi_uniffi.GitStashEntry
import uniffi.orbit_ffi_uniffi.GuardianAuditEntry
import uniffi.orbit_ffi_uniffi.GuardianConfigSnapshotView
import uniffi.orbit_ffi_uniffi.GuardianPolicyConfig
import uniffi.orbit_ffi_uniffi.GuardianRiskLevel
import uniffi.orbit_ffi_uniffi.MobileCoreListener
import uniffi.orbit_ffi_uniffi.MonitorKind
import uniffi.orbit_ffi_uniffi.OrbitMobileCore
import uniffi.orbit_ffi_uniffi.PermissionRuleRecord
import uniffi.orbit_ffi_uniffi.PersonalRouterConfig
import uniffi.orbit_ffi_uniffi.PlanApprovalAction
import uniffi.orbit_ffi_uniffi.PushPreferences
import uniffi.orbit_ffi_uniffi.RouterHostCapabilities
import uniffi.orbit_ffi_uniffi.RouterStatusSnapshot
import uniffi.orbit_ffi_uniffi.SearchMessagesRequest
import uniffi.orbit_ffi_uniffi.SideQuestionListener
import uniffi.orbit_ffi_uniffi.StartDagWorkflowRequest
import uniffi.orbit_ffi_uniffi.StartGoalRunRequest
import uniffi.orbit_ffi_uniffi.StartMonitorWatchRequest
import uniffi.orbit_ffi_uniffi.TimerCondition
import uniffi.orbit_ffi_uniffi.UpdatePushPreferencesRequest
import uniffi.orbit_ffi_uniffi.UpsertPermissionRuleInput
import uniffi.orbit_ffi_uniffi.defaultEffortDescription
import uniffi.orbit_ffi_uniffi.fallbackProviderCatalog
import uniffi.orbit_ffi_uniffi.formatCatalogModelLabel
import uniffi.orbit_ffi_uniffi.formatEffortLabel
import uniffi.orbit_ffi_uniffi.resolveSupportedEffortForModel
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

@Immutable
data class QuotedDiffSnippet(
    val id: String = UUID.randomUUID().toString(),
    val path: String,
    val lineLabel: String,
    val content: String,
    val isAssistantExcerpt: Boolean = false,
) {
    val badgeLabel: String
        get() = when {
            isAssistantExcerpt -> lineLabel.ifBlank { "Quoted reply" }
            lineLabel.isBlank() -> OrbitFormatters.shortPath(path)
            else -> "${OrbitFormatters.shortPath(path)}:$lineLabel"
        }
}

@Immutable
data class StagedAttachmentItem(
    val id: String = UUID.randomUUID().toString(),
    val path: String,
    val filename: String,
    val sizeBytes: Long,
    val isImage: Boolean,
    val previewBytes: ByteArray? = null,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is StagedAttachmentItem) return false
        return id == other.id &&
            path == other.path &&
            filename == other.filename &&
            sizeBytes == other.sizeBytes &&
            isImage == other.isImage
    }

    override fun hashCode(): Int {
        var result = id.hashCode()
        result = 31 * result + path.hashCode()
        result = 31 * result + filename.hashCode()
        result = 31 * result + sizeBytes.hashCode()
        result = 31 * result + isImage.hashCode()
        return result
    }
}

@Immutable
data class InlineMentionRegistration(
    val token: String,
    val kind: String,
    val path: String? = null,
    val staged: Boolean = false,
    val label: String = "",
)

@Immutable
data class QueuedPromptItem(
    val id: String = UUID.randomUUID().toString(),
    val text: String,
    val previewText: String,
    val mentionedFiles: List<String> = emptyList(),
    val stagedAttachments: List<StagedAttachmentItem> = emptyList(),
    val inlineMentions: List<InlineMentionRegistration> = emptyList(),
    val includeGitDiff: Boolean = false,
    val includeStagedDiff: Boolean = false,
    val includeTerminal: Boolean = false,
    val activeSlashCommand: String? = null,
    val quotedSnippets: List<QuotedDiffSnippet> = emptyList(),
    val commandInvocation: FfiSlashCommandInvocation? = null,
)

@Immutable
data class ScopedComposerExtras(
    val mentionedFiles: List<String> = emptyList(),
    val stagedAttachments: List<StagedAttachmentItem> = emptyList(),
    val inlineMentions: List<InlineMentionRegistration> = emptyList(),
    val includeGitDiff: Boolean = false,
    val includeStagedDiff: Boolean = false,
    val includeTerminal: Boolean = false,
    val activeSlashCommand: String? = null,
    val quotedSnippets: List<QuotedDiffSnippet> = emptyList(),
    val extraDirs: List<String> = emptyList(),
    val worktreeBranch: String? = null,
) {
    val isEmpty: Boolean
        get() = mentionedFiles.isEmpty() &&
            stagedAttachments.isEmpty() &&
            inlineMentions.isEmpty() &&
            !includeGitDiff &&
            !includeStagedDiff &&
            !includeTerminal &&
            activeSlashCommand == null &&
            quotedSnippets.isEmpty() &&
            extraDirs.isEmpty() &&
            worktreeBranch == null
}

internal fun ComposerDraftState.extractScopedExtras(): ScopedComposerExtras = ScopedComposerExtras(
    mentionedFiles = mentionedFiles,
    stagedAttachments = stagedAttachments,
    inlineMentions = inlineMentions,
    includeGitDiff = includeGitDiff,
    includeStagedDiff = includeStagedDiff,
    includeTerminal = includeTerminal,
    activeSlashCommand = activeSlashCommand,
    quotedSnippets = quotedSnippets,
    extraDirs = extraDirs,
    worktreeBranch = worktreeBranch,
)

internal fun applyScopedComposerTransition(
    base: ComposerDraftState,
    restoredText: String,
    restoredExtras: ScopedComposerExtras?,
    provider: FfiProviderKind = base.provider,
    model: String? = base.model,
    effort: FfiReasoningEffort? = base.effort,
    mode: FfiSessionMode = base.mode,
): ComposerDraftState {
    val extras = restoredExtras ?: ScopedComposerExtras()
    return base.copy(
        text = restoredText,
        provider = provider,
        model = model,
        effort = effort,
        mode = mode,
        mentionedFiles = extras.mentionedFiles,
        stagedAttachments = extras.stagedAttachments,
        inlineMentions = extras.inlineMentions,
        isStagingAttachment = false,
        includeGitDiff = extras.includeGitDiff,
        includeStagedDiff = extras.includeStagedDiff,
        includeTerminal = extras.includeTerminal,
        activeSlashCommand = extras.activeSlashCommand,
        quotedSnippets = extras.quotedSnippets,
        extraDirs = extras.extraDirs,
        worktreeBranch = extras.worktreeBranch,
    )
}

internal fun buildComposerScopeKey(hostId: String?, agentId: String?, isNewSession: Boolean): String? {
    val cleanHost = hostId?.trim().orEmpty()
    if (cleanHost.isEmpty()) return null
    val scope = if (isNewSession || agentId.isNullOrBlank()) "__draft__" else agentId.trim()
    return "$cleanHost::$scope"
}

/**
 * Pure, retry-safe composer scope save + restore executed atomically inside `MutableStateFlow.update`.
 * Reads the authoritative `prev` scope from `prev` itself and updates the immutable
 * `composerExtrasByScope` map in the same state transition as switching host/agent/draft.
 */
internal fun transitionScopedComposerInState(
    prev: OrbitUiState,
    nextScope: String?,
    restoredText: String,
    provider: FfiProviderKind = prev.composer.provider,
    model: String? = prev.composer.model,
    effort: FfiReasoningEffort? = prev.composer.effort,
    mode: FfiSessionMode = prev.composer.mode,
): Pair<ComposerDraftState, Map<String, ScopedComposerExtras>> {
    val livePrevScope = buildComposerScopeKey(
        hostId = prev.selectedHostId,
        agentId = prev.selectedAgentId,
        isNewSession = prev.isNewSessionMode,
    )
    if (livePrevScope != null && livePrevScope == nextScope) {
        return prev.composer.copy(
            provider = provider,
            model = model,
            effort = effort,
            mode = mode,
        ) to prev.composerExtrasByScope
    }
    val updatedExtrasMap = if (livePrevScope == null) {
        prev.composerExtrasByScope
    } else {
        val extras = prev.composer.extractScopedExtras()
        if (extras.isEmpty) {
            prev.composerExtrasByScope - livePrevScope
        } else {
            prev.composerExtrasByScope + (livePrevScope to extras)
        }
    }
    val restoredExtras = nextScope?.let { updatedExtrasMap[it] }
    val nextComposer = applyScopedComposerTransition(
        base = prev.composer,
        restoredText = restoredText,
        restoredExtras = restoredExtras,
        provider = provider,
        model = model,
        effort = effort,
        mode = mode,
    )
    return nextComposer to updatedExtrasMap
}

/**
 * Pure, atomic, retry-safe state transition for asynchronous attachment upload completion.
 * Keeps live composer and per-scope attachment cache in a single `OrbitUiState` CAS update so
 * switching B -> A concurrently with upload completion can never lose or duplicate an attachment.
 */
internal fun applyStagedAttachmentCompletionAtomic(
    prev: OrbitUiState,
    originHostId: String,
    originScope: String?,
    item: StagedAttachmentItem?,
): OrbitUiState {
    val liveScope = buildComposerScopeKey(
        hostId = prev.selectedHostId,
        agentId = prev.selectedAgentId,
        isNewSession = prev.isNewSessionMode,
    )
    if (originScope != null && liveScope == originScope) {
        return prev.copy(
            composer = prev.composer.copy(
                stagedAttachments = if (item != null) {
                    prev.composer.stagedAttachments + item
                } else {
                    prev.composer.stagedAttachments
                },
                isStagingAttachment = false,
            ),
        )
    }
    if (item != null && originScope != null && prev.hosts.any { it.hostId == originHostId }) {
        val existing = prev.composerExtrasByScope[originScope] ?: ScopedComposerExtras()
        val updated = existing.copy(stagedAttachments = existing.stagedAttachments + item)
        return prev.copy(
            composerExtrasByScope = prev.composerExtrasByScope + (originScope to updated),
        )
    }
    return prev
}

internal fun scheduleRunsCacheKey(hostId: String, scheduleId: String): String =
    "${hostId.trim()}::$scheduleId"

@Immutable
data class ComposerDraftState(
    val text: String = "",
    val provider: FfiProviderKind = FfiProviderKind.CLAUDE_CODE,
    val model: String? = null,
    val effort: FfiReasoningEffort? = null,
    val fastMode: Boolean = false,
    val mode: FfiSessionMode = FfiSessionMode.AcceptEdits,
    val mentionedFiles: List<String> = emptyList(),
    val stagedAttachments: List<StagedAttachmentItem> = emptyList(),
    val inlineMentions: List<InlineMentionRegistration> = emptyList(),
    val isStagingAttachment: Boolean = false,
    val includeGitDiff: Boolean = false,
    val includeStagedDiff: Boolean = false,
    val includeTerminal: Boolean = false,
    val activeSlashCommand: String? = null,
    val quotedSnippets: List<QuotedDiffSnippet> = emptyList(),
    val extraDirs: List<String> = emptyList(),
    val worktreeBranch: String? = null,
) {
    val hasContextAttachments: Boolean
        get() = mentionedFiles.isNotEmpty() ||
            stagedAttachments.isNotEmpty() ||
            includeGitDiff ||
            includeStagedDiff ||
            includeTerminal ||
            activeSlashCommand != null ||
            quotedSnippets.isNotEmpty()

    val canSend: Boolean
        get() = text.isNotBlank() || hasContextAttachments
}

enum class OrbitSidebarProjectSort(val label: String) {
    RECENT("Recent"),
    NAME("Name"),
    MANUAL("Manual"),
    ;

    fun toFfi(): FfiSidebarProjectSort = when (this) {
        RECENT -> FfiSidebarProjectSort.RECENT
        NAME -> FfiSidebarProjectSort.ALPHABETICAL
        MANUAL -> FfiSidebarProjectSort.MANUAL
    }

    companion object {
        fun fromFfi(ffi: FfiSidebarProjectSort): OrbitSidebarProjectSort = when (ffi) {
            FfiSidebarProjectSort.RECENT -> RECENT
            FfiSidebarProjectSort.ALPHABETICAL -> NAME
            FfiSidebarProjectSort.MANUAL -> MANUAL
        }
    }
}

enum class OrbitSidebarThreadFilter(val label: String) {
    ALL("All Conversations"),
    ACTIVE_AND_UNREAD("Active & Unread"),
    ;

    fun toFfi(): FfiSidebarThreadFilter = when (this) {
        ALL -> FfiSidebarThreadFilter.ALL
        ACTIVE_AND_UNREAD -> FfiSidebarThreadFilter.ACTIVE_UNREAD
    }

    companion object {
        fun fromFfi(ffi: FfiSidebarThreadFilter): OrbitSidebarThreadFilter = when (ffi) {
            FfiSidebarThreadFilter.ALL -> ALL
            FfiSidebarThreadFilter.ACTIVE_UNREAD -> ACTIVE_AND_UNREAD
        }
    }
}

@Immutable
data class OverviewPendingDecision(
    val hostId: String,
    val hostName: String,
    val agentId: String,
    val agentTitle: String,
    val permission: FfiTimelineItem.PermissionRequest,
    val isSafeLowRisk: Boolean,
    val isPlanApproval: Boolean,
    val riskLevel: GuardianRiskLevel? = null,
)

@Immutable
data class OrbitUiState(
    val appearanceMode: OrbitAppearanceMode = OrbitAppearanceMode.SYSTEM,
    val isPermanentDrawerCollapsed: Boolean = false,
    val hosts: List<FfiHostCard> = emptyList(),
    val projects: List<FfiClientProject> = emptyList(),
    val totalPendingApprovals: UInt = 0u,
    val personalAgentNeedsYouCount: UInt = 0u,
    val personalAgentRunningCount: UInt = 0u,
    val selectedHostId: String? = null,
    val hostSelectionEpoch: Long = 0L,
    val hostDetail: FfiHostDetail? = null,
    val hostDetailsByHostId: Map<String, FfiHostDetail> = emptyMap(),
    val selectedAgentId: String? = null,
    val isNewSessionMode: Boolean = false,
    val isNetworkOffline: Boolean = false,
    val draftUseWorktree: Boolean = false,
    val agentStage: FfiAgentStage? = null,
    val sidebarView: FfiFleetSidebar? = null,
    val slashCommands: List<FfiSlashCommand> = emptyList(),
    val activeCwd: String = "~",
    val workspaceFiles: List<String> = emptyList(),
    val gitReview: FfiGitReview? = null,
    val gitStagedMode: Boolean = false,
    val gitSelectedPath: String? = null,
    val isDiffInspectorOpen: Boolean = false,
    val isRefreshingStage: Boolean = false,
    val isRefreshingGitDiff: Boolean = false,
    val terminalScreen: FfiTerminalScreen? = null,
    val terminalCols: UShort = 84u,
    val terminalRows: UShort = 28u,
    val composer: ComposerDraftState = ComposerDraftState(),
    val composerExtrasByScope: Map<String, ScopedComposerExtras> = emptyMap(),
    val queuedPromptsByAgent: Map<String, List<QueuedPromptItem>> = emptyMap(),
    val drawerSearchQuery: String = "",
    val sidebarProjectSort: OrbitSidebarProjectSort = OrbitSidebarProjectSort.RECENT,
    val sidebarThreadFilter: OrbitSidebarThreadFilter = OrbitSidebarThreadFilter.ALL,
    val collapsedProjectIds: Set<String> = emptySet(),
    val collapsedWorkspaceIds: Set<String> = emptySet(),
    val stepDisplayMode: FfiStepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
    val coalesceExploration: Boolean = true,
    val activeTurnSendBehavior: String = "queue",
    val dismissedGoalIds: List<String> = emptyList(),
    val harnessRequestId: Long = 0L,
    val harnessSheetTarget: String? = null,
    val pendingPtyCommand: String? = null,
    val demoPermissions: List<FfiTimelineItem> = emptyList(),
    val demoQuestions: List<FfiTimelineItem> = emptyList(),
    val localDaemonUri: String? = null,
    val scheduleRunsById: Map<String, List<FfiScheduleRunRecord>> = emptyMap(),
    val sideQuestionsByScope: Map<String, List<SideQuestionEntry>> = emptyMap(),
    val sideQuestionDraftsByScope: Map<String, String> = emptyMap(),
    val cloudSyncStatus: FfiCloudSyncStatus? = null,
    val cloudSyncAuthFlow: FfiCloudAuthFlowStart? = null,
    val cloudSyncBusy: Boolean = false,
    val cloudSyncError: String? = null,
    val pushRegistrationStatus: FfiPushRegistrationStatus? = null,
    val pushDevicesSnapshot: FfiPushDevicesSnapshot? = null,
    val showGlobalOverview: Boolean = true,
    val fleetSessions: List<Pair<String, FfiAgentCard>> = emptyList(),
    val overviewPendingDecisions: List<OverviewPendingDecision> = emptyList(),
    val stageHasOlderTurns: Boolean = false,
    val stageOldestLoadedSeq: ULong = 0uL,
    val stageWindowStartTurnIndex: UInt = 0u,
    val stageAuxRevision: ULong = 0uL,
    val isLoadingOlderTurns: Boolean = false,
    val gitPrStatus: GitPrStatus? = null,
    val gitConflicts: List<GitConflictFile> = emptyList(),
    val gitStashes: List<GitStashEntry> = emptyList(),
    val gitMutationBusy: Boolean = false,
    val generatedCommitMessage: String? = null,
    val routerHosts: List<RouterHostCapabilities> = emptyList(),
    val routerStatus: RouterStatusSnapshot? = null,
    val fleetMeshSnapshot: Map<String, List<ConnectedHostSummary>> = emptyMap(),
    val isLoadingRouterMesh: Boolean = false,
    val globalSearchQuery: String = "",
    val globalSearchHits: List<ConversationSearchHit> = emptyList(),
    val globalSearchRemoteQueried: UInt = 0u,
    val globalSearchRemoteFailed: UInt = 0u,
    val isSearchingGlobal: Boolean = false,
    val permissionRules: List<PermissionRuleRecord> = emptyList(),
    val guardianSnapshot: GuardianConfigSnapshotView? = null,
    val contextOccupancy: FfiContextOccupancyBreakdown? = null,
    val usageInsights: FfiUsageInsightsSnapshot? = null,
    val usageInsightsDays: UInt = 30u,
    val pendingSheetTriggerId: Long = 0L,
    val pendingSheetTrigger: String? = null,
    val pendingDeepLinkConfirmation: PendingDeepLinkConfirmation? = null,
    val lastError: String? = null,
    val toastMessage: String? = null,
) {
    val activeWorkspaceId: String?
        get() = activeAgent?.workspaceId?.takeIf { it.isNotBlank() }
            ?: hostDetail?.workspaces?.firstOrNull {
                OrbitFormatters.pathsEquivalent(it.cwd, activeCwd)
            }?.workspaceId
            ?: hostDetail?.workspaces?.firstOrNull()?.workspaceId

    val activeSideQuestionScopeKey: String
        get() {
            val hid = selectedHostId ?: "none"
            val aid = selectedAgentId?.takeIf { !isNewSessionMode } ?: "draft:$activeCwd"
            return "$hid::$aid"
        }

    internal fun nextHostSelectionEpoch(nextHostId: String?): Long =
        if (selectedHostId != nextHostId) hostSelectionEpoch + 1L else hostSelectionEpoch

    val activeSideQuestions: List<SideQuestionEntry>
        get() = sideQuestionsByScope[activeSideQuestionScopeKey].orEmpty()

    val activeSideQuestionDraft: String
        get() = sideQuestionDraftsByScope[activeSideQuestionScopeKey].orEmpty()
    val selectedHost: FfiHostCard?
        get() = hostDetail?.host?.takeIf { it.hostId == selectedHostId } ?: hosts.firstOrNull { it.hostId == selectedHostId }

    fun detailForHost(hostId: String?): FfiHostDetail? {
        val clean = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        return hostDetail?.takeIf { it.host.hostId == clean } ?: hostDetailsByHostId[clean]
    }

    val allArchivedAgents: List<Pair<String, FfiAgentCard>>
        get() {
            val seen = HashSet<String>()
            val out = ArrayList<Pair<String, FfiAgentCard>>()
            val orderedHostIds = buildList {
                hosts.forEach { add(it.hostId) }
                selectedHostId?.let { if (it !in this) add(it) }
                hostDetailsByHostId.keys.forEach { if (it !in this) add(it) }
            }
            for (hid in orderedHostIds) {
                val detail = detailForHost(hid) ?: continue
                for (ag in detail.archivedAgents) {
                    val key = "$hid::${ag.agentId}"
                    if (seen.add(key)) {
                        out.add(hid to ag)
                    }
                }
            }
            return out.sortedByDescending { (_, ag) ->
                ag.archivedAtRfc3339?.takeIf { it.isNotBlank() } ?: ag.updatedAtRfc3339
            }
        }

    val totalArchivedAgentsCount: Int
        get() {
            var count = 0
            val seen = HashSet<String>()
            val orderedHostIds = if (hosts.isNotEmpty()) {
                hosts.map { it.hostId }
            } else {
                listOfNotNull(selectedHostId)
            }
            for (hid in orderedHostIds) {
                val detail = detailForHost(hid) ?: continue
                for (ag in detail.archivedAgents) {
                    if (seen.add("$hid::${ag.agentId}")) {
                        count += 1
                    }
                }
            }
            return count
        }

    val activeAgent: FfiAgentCard?
        get() {
            val aid = selectedAgentId?.takeIf { !isNewSessionMode } ?: return null
            val hostCard = hostDetail
                ?.takeIf { selectedHostId == null || it.host.hostId == selectedHostId }
                ?.agents
                ?.firstOrNull { it.agentId == aid }
            val stageCard = agentStage
                ?.takeIf { selectedHostId == null || it.hostId == selectedHostId }
                ?.agent
                ?.takeIf { it.agentId == aid }
            return when {
                hostCard == null -> stageCard
                stageCard == null -> hostCard
                stageCard.latestSeq > hostCard.latestSeq -> stageCard
                hostCard.latestSeq > stageCard.latestSeq -> hostCard
                else -> {
                    // Equal latestSeq: prefer settled state so stale hostDetail never shadows a freshly settled stageCard.
                    val stageBusy = stageCard.isForegroundRunning() || stageCard.isAwaitingPermission
                    val hostBusy = hostCard.isForegroundRunning() || hostCard.isAwaitingPermission
                    when {
                        !stageBusy && hostBusy -> stageCard
                        !hostBusy && stageBusy -> hostCard
                        !stageCard.isForegroundRunning() && hostCard.isForegroundRunning() -> stageCard
                        else -> hostCard
                    }
                }
            }
        }

    val activeQueuedPrompts: List<QueuedPromptItem>
        get() {
            val hId = selectedHostId ?: return emptyList()
            val aId = selectedAgentId?.takeIf { !isNewSessionMode } ?: return emptyList()
            val key = "$hId::$aId"
            val localList = queuedPromptsByAgent[key].orEmpty()
            if (selectedHost?.supportsServerQueue == true) {
                // Prefer fresh `hostDetail.agents` over `agentStage.agent` because queue mutations
                // broadcast `HostChanged` without necessarily triggering `TimelineChanged`.
                val freshCard = hostDetail?.agents?.firstOrNull { it.agentId == aId } ?: activeAgent
                val serverList = freshCard?.queuedPrompts.orEmpty()
                return serverList.map { q ->
                    val cached = localList.firstOrNull { it.id == q.queueId }
                    if (cached != null) {
                        cached
                    } else {
                        QueuedPromptItem(
                            id = q.queueId,
                            text = q.displayText,
                            previewText = q.displayText.lineSequence().firstOrNull()?.trim().orEmpty()
                                .ifBlank { q.badges.joinToString(" ") { it.label } },
                        )
                    }
                }
            }
            return localList
        }

    val isActiveAgentPersonalAgent: Boolean
        get() = !isNewSessionMode && (activeAgent?.isPersonalRouter == true)

    val isActiveAgentRunning: Boolean
        get() = !isNewSessionMode && (activeAgent?.isForegroundRunning() == true)

    val otherHostsPendingApprovals: UInt
        get() = hosts
            .filter { it.hostId != selectedHostId }
            .sumOf { it.pendingApprovalCount }

    val activeGitBranch: String?
        get() {
            gitReview?.branch?.trim()?.takeIf { it.isNotEmpty() }?.let { return it }
            val detail = hostDetail ?: return null
            detail.discoveredProjects
                .firstOrNull { OrbitFormatters.pathsEquivalent(it.path, activeCwd) }
                ?.gitBranch?.trim()?.takeIf { it.isNotEmpty() }
                ?.let { return it }
            detail.workspaces
                .firstOrNull { OrbitFormatters.pathsEquivalent(it.cwd, activeCwd) }
                ?.gitBranch?.trim()?.takeIf { it.isNotEmpty() }
                ?.let { return it }
            return null
        }

    val launchpadProjects: List<FfiLaunchpadProject>
        get() {
            val hid = selectedHostId ?: return emptyList()
            return sidebarView?.launchpadProjects.orEmpty().filter { it.hostId == hid }
        }

    fun threadKey(hostId: String, agentId: String): String = "$hostId::$agentId"

    fun isThreadPinned(hostId: String, agentId: String): Boolean =
        sidebarView?.pinnedConversations.orEmpty().any {
            it.hostId == hostId && it.agent.agentId == agentId
        }

    fun isThreadUnread(hostId: String, agent: FfiAgentCard): Boolean {
        if (selectedHostId == hostId && !isNewSessionMode && selectedAgentId == agent.agentId) {
            return false
        }
        if (agent.isForegroundRunning() || agent.isAwaitingPermission) {
            return false
        }
        sidebarView?.pinnedConversations.orEmpty()
            .firstOrNull { it.hostId == hostId && it.agent.agentId == agent.agentId }
            ?.let { return it.isUnread }
        sidebarView?.projects.orEmpty()
            .filter { it.hostId == hostId }
            .forEach { grp ->
                grp.conversations.firstOrNull { it.agent.agentId == agent.agentId }?.let { return it.isUnread }
            }
        return false
    }
}

object OrbitFormatters {
    fun providerLabel(provider: FfiProviderKind): String = when (provider) {
        FfiProviderKind.ANTIGRAVITY -> "Antigravity"
        FfiProviderKind.CODEX -> "Codex"
        FfiProviderKind.CLAUDE_CODE -> "Claude Code"
        FfiProviderKind.OPEN_CODE -> "OpenCode"
        FfiProviderKind.GEMINI_CLI -> "Gemini CLI"
        FfiProviderKind.CURSOR_AGENT -> "Cursor Agent"
        FfiProviderKind.COPILOT -> "Copilot"
        FfiProviderKind.GOOSE -> "Goose"
        FfiProviderKind.PI -> "Pi"
        FfiProviderKind.KIMI -> "Kimi"
        FfiProviderKind.CLINE -> "Cline"
        FfiProviderKind.MISTRAL_VIBE -> "Mistral Vibe"
        FfiProviderKind.AUGMENT -> "Augment"
        FfiProviderKind.DSH -> "DeepSeek Harness"
        FfiProviderKind.ACP -> "ACP Agent"
    }

    fun providerShortLabel(provider: FfiProviderKind): String = when (provider) {
        FfiProviderKind.ANTIGRAVITY -> "AGY"
        FfiProviderKind.CODEX -> "Codex"
        FfiProviderKind.CLAUDE_CODE -> "Claude"
        FfiProviderKind.OPEN_CODE -> "OpenCode"
        FfiProviderKind.GEMINI_CLI -> "Gemini"
        FfiProviderKind.CURSOR_AGENT -> "Cursor"
        FfiProviderKind.COPILOT -> "Copilot"
        FfiProviderKind.GOOSE -> "Goose"
        FfiProviderKind.PI -> "Pi"
        FfiProviderKind.KIMI -> "Kimi"
        FfiProviderKind.CLINE -> "Cline"
        FfiProviderKind.MISTRAL_VIBE -> "Mistral"
        FfiProviderKind.AUGMENT -> "Augment"
        FfiProviderKind.DSH -> "DSH"
        FfiProviderKind.ACP -> "ACP"
    }

    fun sessionModeLabel(mode: FfiSessionMode): String = when (mode) {
        FfiSessionMode.Default -> "Always Ask"
        FfiSessionMode.Auto -> "Auto (Guardian)"
        FfiSessionMode.Plan -> "Always Ask"
        FfiSessionMode.AcceptEdits -> "Accept Edits"
        FfiSessionMode.FullAccess -> "Full Access"
        is FfiSessionMode.Custom -> mode.name
    }

    fun normalizeSessionMode(mode: FfiSessionMode): FfiSessionMode = when (mode) {
        FfiSessionMode.Plan -> FfiSessionMode.Default
        else -> mode
    }

    fun routeModeLabel(mode: FfiHostRouteMode): String = when (mode) {
        FfiHostRouteMode.AUTO -> "Auto"
        FfiHostRouteMode.SSH_TUNNEL -> "SSH Tunnel"
        FfiHostRouteMode.DIRECT_ONLY -> "Direct Only"
        FfiHostRouteMode.RELAY_ONLY -> "Relay Only"
    }

    fun connectionLabel(state: FfiConnectionState, viaSsh: Boolean = false): String = when (state) {
        FfiConnectionState.ONLINE_DIRECT -> if (viaSsh) "SSH" else "LAN Direct"
        FfiConnectionState.ONLINE_RELAY -> "Relay"
        FfiConnectionState.CONNECTING_DIRECT -> "Connecting"
        FfiConnectionState.CONNECTING_RELAY -> "Connecting Relay"
        FfiConnectionState.DISCONNECTED -> "Offline"
    }

    fun topBarConnectionLabel(state: FfiConnectionState, viaSsh: Boolean = false): String = when (state) {
        FfiConnectionState.ONLINE_DIRECT -> if (viaSsh) "SSH" else "Direct"
        FfiConnectionState.ONLINE_RELAY -> "Relay"
        FfiConnectionState.CONNECTING_DIRECT, FfiConnectionState.CONNECTING_RELAY -> "Connecting"
        FfiConnectionState.DISCONNECTED -> "Offline"
    }

    private fun hasWindowsDrivePrefix(path: String): Boolean =
        path.length >= 2 && path[0].isLetter() && path[1] == ':'

    fun stripWindowsVerbatimPrefix(raw: String): String {
        val trimmed = raw.trim()
        if (trimmed.length >= 8 && trimmed.substring(0, 8).equals("\\\\?\\UNC\\", ignoreCase = true)) {
            return "\\\\" + trimmed.substring(8)
        }
        if (trimmed.startsWith("\\\\?\\")) {
            return trimmed.substring(4)
        }
        return trimmed
    }

    fun normalizeConflictFilePath(raw: String): String {
        val stripped = stripWindowsVerbatimPrefix(raw)
        if (stripped.isEmpty()) return ""
        val isUnc = stripped.startsWith("\\\\") || stripped.startsWith("//")
        var norm = stripped.replace('\\', '/')
        while (norm.contains("//")) {
            norm = norm.replace("//", "/")
        }
        if (isUnc && norm.startsWith("/")) {
            norm = "/$norm"
        }
        while (norm.startsWith("./")) {
            norm = norm.removePrefix("./")
        }
        while (norm.length > 1 && norm.endsWith("/")) {
            val isDriveRoot = norm.length == 3 && hasWindowsDrivePrefix(norm) && norm[2] == '/'
            if (isDriveRoot || norm == "//") break
            norm = norm.dropLast(1)
        }
        return norm
    }

    fun conflictFilePathKey(raw: String, caseInsensitive: Boolean = false): String {
        val norm = normalizeConflictFilePath(raw)
        if (norm.isEmpty()) return ""
        val isWinAbs = norm.startsWith("//") || hasWindowsDrivePrefix(norm)
        return if (caseInsensitive || isWinAbs) norm.lowercase() else norm
    }

    fun shortFileLabel(path: String, rootCwd: String): String {
        val normPath = normalizeConflictFilePath(path)
        if (normPath.isEmpty()) return ""
        val normRoot = normalizeConflictFilePath(rootCwd)
        if (normRoot.isNotEmpty()) {
            val caseFold = (hasWindowsDrivePrefix(normPath) || normPath.startsWith("//")) &&
                (hasWindowsDrivePrefix(normRoot) || normRoot.startsWith("//"))
            if (normPath == normRoot || (caseFold && normPath.equals(normRoot, ignoreCase = true))) {
                return "."
            }
            val prefix = if (normRoot == "/" || normRoot.endsWith("/")) normRoot else "$normRoot/"
            if (normPath.startsWith(prefix, ignoreCase = caseFold)) {
                return normPath.substring(prefix.length).ifEmpty { "." }
            }
        }
        return normPath
    }

    private fun normalizeComparablePath(raw: String): String {
        val normalized = stripWindowsVerbatimPrefix(raw).replace('\\', '/')
        val trimmed = if (normalized.length > 1) normalized.trimEnd('/') else normalized
        return if (hasWindowsDrivePrefix(trimmed)) {
            trimmed[0].lowercaseChar() + trimmed.substring(1)
        } else {
            trimmed
        }
    }

    fun shortPath(path: String): String {
        val normalized = path.trim().replace('\\', '/')
        if (normalized == "/") return "/"
        val trimmed = normalized.trimEnd('/')
        if (trimmed.isEmpty() || trimmed == "~") return "~"
        val idx = trimmed.lastIndexOf('/')
        return if (idx >= 0 && idx < trimmed.length - 1) trimmed.substring(idx + 1) else trimmed
    }

    fun compactPath(path: String): String {
        val normalized = path.trim().replace('\\', '/')
        if (normalized.isEmpty() || normalized == "~") return "~"
        val isWindowsDriveRoot = normalized.length == 3 &&
            normalized[0].isLetter() &&
            normalized[1] == ':' &&
            normalized[2] == '/'
        if (isWindowsDriveRoot) return normalized
        val clean = if (normalized.length > 1) normalized.trimEnd('/') else normalized
        val parts = clean.split('/').filter { it.isNotEmpty() }
        if (clean.startsWith("/") && parts.size >= 2 && (parts[0] == "Users" || parts[0] == "home")) {
            val rest = parts.drop(2)
            return if (rest.isEmpty()) "~" else "~/" + rest.joinToString("/")
        }
        if (parts.size >= 3 &&
            parts[0].length == 2 &&
            parts[0][0].isLetter() &&
            parts[0][1] == ':' &&
            parts[1].equals("Users", ignoreCase = true)
        ) {
            val rest = parts.drop(3)
            return if (rest.isEmpty()) "~" else "~/" + rest.joinToString("/")
        }
        return clean
    }

    fun pathsEquivalent(first: String, second: String): Boolean {
        val a = normalizeComparablePath(first)
        val b = normalizeComparablePath(second)
        val bothWindows = hasWindowsDrivePrefix(a) && hasWindowsDrivePrefix(b)
        if (a == b || (bothWindows && a.equals(b, ignoreCase = true))) return true
        val eitherWindows = hasWindowsDrivePrefix(a) || hasWindowsDrivePrefix(b)
        if (b.startsWith("~/")) {
            val suffix = "/" + b.removePrefix("~/")
            if (a.endsWith(suffix, ignoreCase = eitherWindows)) return true
        }
        if (a.startsWith("~/")) {
            val suffix = "/" + a.removePrefix("~/")
            if (b.endsWith(suffix, ignoreCase = eitherWindows)) return true
        }
        return false
    }

    fun catalogFor(detail: FfiHostDetail?, provider: FfiProviderKind): FfiProviderModelCatalog =
        detail?.providerCatalogs?.firstOrNull { it.provider == provider }
            ?: fallbackProviderCatalog(provider)

    fun modelLabel(catalog: FfiProviderModelCatalog, rawModelId: String?): String =
        formatCatalogModelLabel(catalog, rawModelId)

    fun effortLabel(effort: FfiReasoningEffort): String =
        formatEffortLabel(effort)

    fun compactEffortLabel(effort: FfiReasoningEffort): String {
        val full = effortLabel(effort)
        return when {
            effort == FfiReasoningEffort.MEDIUM || full.equals("Medium", ignoreCase = true) -> "Med"
            effort == FfiReasoningEffort.XHIGH || full.equals("Extra High", ignoreCase = true) -> "XHigh"
            else -> full
        }
    }

    fun effortDescription(effort: FfiReasoningEffort): String =
        defaultEffortDescription(effort)

    fun resolveEffort(
        spec: FfiProviderModelSpec?,
        desired: FfiReasoningEffort?,
        catalogDefault: FfiReasoningEffort?,
    ): FfiReasoningEffort? = resolveSupportedEffortForModel(spec, desired, catalogDefault)

    fun relativeTimeLabel(unixSecs: Long): String {
        if (unixSecs <= 0L) return ""
        val nowSecs = System.currentTimeMillis() / 1000L
        val delta = (nowSecs - unixSecs).coerceAtLeast(0L)
        return when {
            delta < 60L -> "just now"
            delta < 3_600L -> "${delta / 60L}m ago"
            delta < 86_400L -> "${delta / 3_600L}h ago"
            else -> "${delta / 86_400L}d ago"
        }
    }

    fun stripWorkspacePrefix(path: String, cwd: String): String {
        val cleanPath = path.trim().replace('\\', '/')
        val cleanCwd = cwd.trim().replace('\\', '/').trimEnd('/')
        if (cleanPath.isEmpty() || cleanCwd.isEmpty() || cleanCwd == "~") return cleanPath
        val ignoreCase = hasWindowsDrivePrefix(cleanPath) && hasWindowsDrivePrefix(cleanCwd)
        return when {
            cleanPath.equals(cleanCwd, ignoreCase = ignoreCase) -> "."
            cleanPath.startsWith("$cleanCwd/", ignoreCase = ignoreCase) -> cleanPath.substring(cleanCwd.length + 1)
            else -> cleanPath
        }
    }

    fun parseRfc3339EpochMs(rfc3339: String): Long? {
        val trimmed = rfc3339.trim()
        if (trimmed.isEmpty()) return null
        return runCatching { java.time.Instant.parse(trimmed).toEpochMilli() }.getOrNull()
            ?: runCatching { java.time.OffsetDateTime.parse(trimmed).toInstant().toEpochMilli() }.getOrNull()
    }

    fun compactRelativeTime(rfc3339: String): String {
        val epochMs = parseRfc3339EpochMs(rfc3339) ?: return ""
        val deltaSecs = ((System.currentTimeMillis() - epochMs) / 1000L).coerceAtLeast(0L)
        return when {
            deltaSecs < 60L -> "now"
            deltaSecs < 3600L -> "${deltaSecs / 60L}m"
            deltaSecs < 86_400L -> "${deltaSecs / 3600L}h"
            deltaSecs < 604_800L -> "${deltaSecs / 86_400L}d"
            else -> "${deltaSecs / 604_800L}w"
        }
    }
}

fun FfiAgentCard.isBackgroundWaiting(): Boolean {
    when (this.activityState) {
        FfiAgentActivityState.WAITING_FOR_BACKGROUND_TASK,
        FfiAgentActivityState.WAITING_FOR_TIMER -> return true
        FfiAgentActivityState.WAITING_FOR_SUBAGENT,
        FfiAgentActivityState.WAITING_FOR_GOAL,
        FfiAgentActivityState.INITIALIZING,
        FfiAgentActivityState.THINKING,
        FfiAgentActivityState.WORKING,
        FfiAgentActivityState.AWAITING_PERMISSION,
        FfiAgentActivityState.IDLE,
        FfiAgentActivityState.ERROR,
        FfiAgentActivityState.CLOSED -> return false
        null -> {}
    }
    if (this.isBackgroundWaiting) return true
    if (this.isForegroundRunning) return false
    if (hasBackgroundTasks) return true
    val lower = statusLabel.trim().lowercase()
    return lower.startsWith("waiting")
        || lower == "background task"
        || (lower.contains("background task") && lower.startsWith("running ("))
}

fun FfiAgentCard.isForegroundRunning(): Boolean {
    when (this.activityState) {
        FfiAgentActivityState.INITIALIZING,
        FfiAgentActivityState.THINKING,
        FfiAgentActivityState.WORKING -> return true
        FfiAgentActivityState.IDLE,
        FfiAgentActivityState.AWAITING_PERMISSION,
        FfiAgentActivityState.WAITING_FOR_SUBAGENT,
        FfiAgentActivityState.WAITING_FOR_BACKGROUND_TASK,
        FfiAgentActivityState.WAITING_FOR_TIMER,
        FfiAgentActivityState.WAITING_FOR_GOAL,
        FfiAgentActivityState.ERROR,
        FfiAgentActivityState.CLOSED -> return false
        null -> {}
    }
    if (this.isForegroundRunning) return true
    if (this.isBackgroundWaiting) return false
    return isRunning && !isBackgroundWaiting()
}

fun FfiAgentCard.isTimerWaiting(): Boolean =
    this.activityState == FfiAgentActivityState.WAITING_FOR_TIMER ||
        (!isForegroundRunning() && hasArmedTimers)

fun FfiAgentCard.isAsyncWorkRunning(): Boolean {
    when (this.activityState) {
        FfiAgentActivityState.WAITING_FOR_SUBAGENT,
        FfiAgentActivityState.WAITING_FOR_BACKGROUND_TASK,
        FfiAgentActivityState.WAITING_FOR_GOAL -> return true
        FfiAgentActivityState.WAITING_FOR_TIMER -> return false
        else -> {}
    }
    val w = waitingOn
    if (w != null) {
        if (w.subagents > 0u || w.backgroundTasks > 0u || w.goals > 0u) return true
        if (w.timers > 0u) return false
    }
    if (hasRunningSubagents || hasBackgroundTasks) return true
    return hasPendingAsyncWork && !hasArmedTimers
}

fun FfiAgentCard.isSessionInFlight(): Boolean =
    isForegroundRunning() ||
        this.activityState == FfiAgentActivityState.WAITING_FOR_SUBAGENT ||
        this.activityState == FfiAgentActivityState.WAITING_FOR_BACKGROUND_TASK ||
        this.activityState == FfiAgentActivityState.WAITING_FOR_TIMER ||
        this.activityState == FfiAgentActivityState.WAITING_FOR_GOAL ||
        hasRunningSubagents ||
        hasBackgroundTasks ||
        hasArmedTimers ||
        hasPendingAsyncWork

internal fun parseStepDisplayModeStorage(
    raw: String?,
    legacyCoalesceExploration: Boolean? = null,
): FfiStepDisplayMode = when (raw?.trim()?.lowercase(java.util.Locale.ROOT)) {
    "always_collapsed" -> FfiStepDisplayMode.ALWAYS_COLLAPSED
    "expand_active" -> FfiStepDisplayMode.EXPAND_ACTIVE
    "always_expanded" -> FfiStepDisplayMode.ALWAYS_EXPANDED
    else -> if (legacyCoalesceExploration == false) {
        FfiStepDisplayMode.ALWAYS_EXPANDED
    } else {
        FfiStepDisplayMode.EXPAND_ACTIVE
    }
}

internal fun FfiStepDisplayMode.toStorageSlug(): String = when (this) {
    FfiStepDisplayMode.ALWAYS_COLLAPSED -> "always_collapsed"
    FfiStepDisplayMode.EXPAND_ACTIVE -> "expand_active"
    FfiStepDisplayMode.ALWAYS_EXPANDED -> "always_expanded"
}

internal fun FfiStepDisplayMode.toCoalesceExploration(): Boolean =
    this != FfiStepDisplayMode.ALWAYS_EXPANDED

internal fun resolveCoalesceExplorationToggle(
    current: FfiStepDisplayMode,
    enabled: Boolean,
): FfiStepDisplayMode = when {
    !enabled -> FfiStepDisplayMode.ALWAYS_EXPANDED
    current == FfiStepDisplayMode.ALWAYS_EXPANDED -> FfiStepDisplayMode.EXPAND_ACTIVE
    else -> current
}

private fun loadSavedStepDisplayMode(prefs: SharedPreferences): FfiStepDisplayMode {
    val raw = prefs.getString(KEY_STEP_DISPLAY_MODE_PREF, null)
    val legacyCoalesce = if (prefs.contains(KEY_LEGACY_COALESCE_EXPLORATION_PREF)) {
        prefs.getBoolean(KEY_LEGACY_COALESCE_EXPLORATION_PREF, true)
    } else {
        null
    }
    return parseStepDisplayModeStorage(raw = raw, legacyCoalesceExploration = legacyCoalesce)
}

private const val KEY_STEP_DISPLAY_MODE_PREF = "step_display_mode"
private const val KEY_LEGACY_COALESCE_EXPLORATION_PREF = "coalesce_exploration"

class OrbitAndroidStore(application: Application) : AndroidViewModel(application) {
    private val prefs = application.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val runningAgentKeys: MutableSet<String> = ConcurrentHashMap.newKeySet()
    private val drainingAgentKeys: MutableSet<String> = ConcurrentHashMap.newKeySet()
    private val notifiedApprovalAgentKeys: MutableSet<String> = ConcurrentHashMap.newKeySet()
    private val awaitingRemoteOlderPrependAtMs: ConcurrentHashMap<String, Long> = ConcurrentHashMap()
    private val draftSelectionsByProvider: MutableMap<FfiProviderKind, Pair<String?, FfiReasoningEffort?>> =
        ConcurrentHashMap()
    @Volatile
    private var cloudSyncPollJob: Job? = null
    @Volatile
    private var isAppInForeground: Boolean = true
    private val wasBackgrounded = AtomicBoolean(false)
    @Volatile
    private var pendingDeepLink: Pair<String, String>? = null
    @Volatile
    private var hasUserCustomizedDraftModel: Boolean = false
    internal val coreReady = CompletableDeferred<OrbitMobileCore?>()
    @Volatile
    private var pendingSelectLatestSession: Boolean = false

    private val initialStepDisplayMode: FfiStepDisplayMode = loadSavedStepDisplayMode(prefs)

    private val _state = MutableStateFlow(
        OrbitUiState(
            appearanceMode = OrbitAppearanceMode.fromStorage(prefs.getString(KEY_APPEARANCE, null)),
            isPermanentDrawerCollapsed = prefs.getBoolean(KEY_DRAWER_COLLAPSED, false),
            draftUseWorktree = prefs.getBoolean(KEY_DRAFT_USE_WORKTREE, false),
            stepDisplayMode = initialStepDisplayMode,
            coalesceExploration = initialStepDisplayMode.toCoalesceExploration(),
            activeCwd = prefs.getString(KEY_LAST_CWD, "~") ?: "~",
            composer = ComposerDraftState(
                mode = loadSavedDefaultPermissionMode(application),
            ),
        )
    )
    val state: StateFlow<OrbitUiState> = _state.asStateFlow()

    private val _timelineChangeEvents = MutableSharedFlow<Pair<String, String>>(
        extraBufferCapacity = 32,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    val timelineChangeEvents: SharedFlow<Pair<String, String>> = _timelineChangeEvents.asSharedFlow()

    private val _hostChangeEvents = MutableSharedFlow<String>(
        extraBufferCapacity = 16,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    val hostChangeEvents: SharedFlow<String> = _hostChangeEvents.asSharedFlow()

    @Volatile
    internal var core: OrbitMobileCore? = null

    @Volatile
    private var cachedFallbackCatalogs: List<FfiProviderModelCatalog> = emptyList()

    private val networkObserver = NetworkConnectivityObserver(
        context = application,
        onOfflineStateChanged = { offline ->
            _state.update { cur ->
                if (cur.isNetworkOffline == offline) cur else cur.copy(isNetworkOffline = offline)
            }
        },
        onNetworkSwitch = {
            viewModelScope.launch(Dispatchers.IO) {
                runCatching { core?.onNetworkChanged() }
            }
        },
    )

    private val terminalInput = kotlinx.coroutines.channels.Channel<Triple<String, UByte, ByteArray>>(256)
    init {
        viewModelScope.launch(Dispatchers.IO) {
            for ((host, slot, bytes) in terminalInput) {
                runCatching {
                    val activeCore = checkNotNull(core ?: coreReady.await()) { "Orbit core is not ready" }
                    activeCore.sendTerminalBytes(host, slot, bytes)
                }.onFailure { postToast(extractErrorMessage(it, "Terminal input failed")) }
            }
        }
    }

    private val coreEventDispatcher = Dispatchers.IO.limitedParallelism(1)
    private val draftSyncDispatcher = Dispatchers.IO.limitedParallelism(1)
    internal val localDraftDispatcher = Dispatchers.IO.limitedParallelism(1)
    private val navigationGeneration = AtomicLong(0L)
    private val contextOccupancyGeneration = AtomicLong(0L)
    private val usageInsightsGeneration = AtomicLong(0L)
    @Volatile
    private var contextOccupancyPollJob: Job? = null
    @Volatile
    private var lastObservedOccupancyScopeKey: String? = null
    @Volatile
    private var lastContextOccupancyScopeKey: String? = null
    @Volatile
    private var inFlightContextOccupancyScopeKey: String? = null
    @Volatile
    private var lastContextOccupancyFetchMs: Long = 0L

    private val composerDraftsByScope = java.util.concurrent.ConcurrentHashMap<String, String>()
    private val lastMarkedSeenByAgent = java.util.concurrent.ConcurrentHashMap<String, Pair<ULong, Long>>()
    private val lastHostChangedHandledMs = java.util.concurrent.ConcurrentHashMap<String, Long>()
    private val pendingHostChangedJobs = java.util.concurrent.ConcurrentHashMap<String, Job>()

    private fun cardNeedsSeenSync(card: FfiAgentCard?): Boolean {
        if (card == null) return false
        val attn = card.attentionLabel
        return card.isUnread || (!attn.isNullOrBlank() && !attn.equals("none", ignoreCase = true))
    }

    private fun markAgentSeenThrottled(
        hostId: String,
        agentId: String,
        seq: ULong,
        immediate: Boolean,
        force: Boolean = false,
        targetCore: OrbitMobileCore? = core,
    ) {
        if (hostId.isBlank() || agentId.isBlank()) return
        if (seq == 0uL) {
            if (force) {
                runCatching { targetCore?.markAgentSeen(hostId, agentId, 0uL) }
            }
            return
        }
        val key = agentQueueKey(hostId, agentId)
        val nowMs = android.os.SystemClock.elapsedRealtime()
        val prev = lastMarkedSeenByAgent[key]
        if (!force && prev != null) {
            // Only skip on exact equality (`seq == prev.first`); if `seq < prev.first` (rewind
            // lowered `latestSeq`), propagate the rewound cursor immediately.
            if (seq == prev.first) return
            if (seq > prev.first && !immediate && (nowMs - prev.second) < 1500L) return
        }
        lastMarkedSeenByAgent[key] = seq to nowMs
        runCatching { targetCore?.markAgentSeen(hostId, agentId, seq) }
    }

    private fun saveComposerTextForScope(scope: String?, text: String) {
        if (scope == null) return
        if (text.isEmpty()) composerDraftsByScope.remove(scope)
        else composerDraftsByScope[scope] = text
    }

    private val listener = object : MobileCoreListener {
        override fun onCoreEvent(event: FfiCoreEvent) {
            viewModelScope.launch(coreEventDispatcher) {
                handleCoreEvent(event)
            }
        }
    }

    init {
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val instance = OrbitRepository.openMobileCore(application)
                core = instance

                if (!prefs.getBoolean(KEY_MIGRATED_THREAD_PREFS_V1, false)) {
                    val legacyPinned = prefs.getStringSet(KEY_PINNED_THREAD_KEYS, emptySet()).orEmpty()
                    if (legacyPinned.isNotEmpty()) {
                        val nowMs = System.currentTimeMillis()
                        val seeds = legacyPinned.mapIndexedNotNull { idx, composite ->
                            val sepIdx = composite.indexOf("::")
                            if (sepIdx <= 0 || sepIdx + 2 >= composite.length) {
                                null
                            } else {
                                FfiThreadPrefSeed(
                                    hostId = composite.substring(0, sepIdx),
                                    agentId = composite.substring(sepIdx + 2),
                                    seenSeq = 0uL,
                                    isPinned = true,
                                    pinnedOrder = idx.toLong(),
                                    updatedAtMs = nowMs,
                                )
                            }
                        }
                        if (seeds.isNotEmpty()) {
                            runCatching { instance.seedThreadPrefs(seeds) }
                        }
                    }
                    prefs.edit()
                        .putBoolean(KEY_MIGRATED_THREAD_PREFS_V1, true)
                        .remove(KEY_PINNED_THREAD_KEYS)
                        .apply()
                }

                cachedFallbackCatalogs = runCatching { instance.fallbackProviderCatalogs() }
                    .getOrDefault(emptyList())
                val commands = runCatching {
                    instance.querySlashCommands(
                        FfiCommandCatalogQuery(platform = FfiClientPlatform.ANDROID)
                    ).map { d ->
                        FfiSlashCommand(
                            id = d.id,
                            command = d.command,
                            label = d.label,
                            description = d.description,
                            shortcutKey = d.shortcutKey,
                            iconKey = d.iconKey,
                            keywords = d.keywords + d.aliases,
                            desktopOnly = false,
                        )
                    }.ifEmpty {
                        instance.slashCommands(FfiClientPlatform.ANDROID, null)
                    }
                }.getOrDefault(emptyList())
                _state.update { it.copy(slashCommands = commands) }

                // Seed legacy SharedPreferences UI prefs once (only_if_unset semantics in Rust)
                // and hydrate unified cross-device preferences before initial sidebar render.
                seedLegacyUiPreferencesInternal(instance)
                hydrateUiPreferencesInternal(instance, refreshSidebarAfter = false)

                instance.subscribeThrottled(listener, 24u)
                networkObserver.start()
                val discovered = runCatching { instance.discoverLocalDaemonUri() }.getOrNull()
                if (discovered != null) {
                    _state.update { it.copy(localDaemonUri = discovered) }
                }
                reloadFleetInternal()
                refreshSidebarInternal()
                val initialSync = runCatching { instance.cloudSyncStatus() }.getOrNull()
                val initialPush = runCatching { instance.pushRegistrationStatus() }.getOrNull()
                _state.update {
                    it.copy(
                        cloudSyncStatus = initialSync ?: it.cloudSyncStatus,
                        pushRegistrationStatus = initialPush ?: it.pushRegistrationStatus,
                    )
                }
                OrbitFirebaseMessagingBridge.attachTokenListener(application) { fcmToken ->
                    registerPushToken(OrbitFirebaseMessagingBridge.PLATFORM_ANDROID_FCM, fcmToken)
                }
                coreReady.complete(instance)
                val initialDefaultMode = loadSavedDefaultPermissionMode(application)
                val initialDefaultModeTs = loadSavedDefaultPermissionModeUpdatedAtMs(application)
                if (initialDefaultMode != FfiSessionMode.Plan) {
                    runCatching { instance.setAccountDefaultMode(initialDefaultMode, initialDefaultModeTs) }
                }
                instance.connectAllHosts()
                _state.value.selectedHostId?.let { reloadHostDetailInternal(it) }
            } catch (t: Throwable) {
                if (!coreReady.isCompleted) {
                    coreReady.complete(null)
                }
                _state.update {
                    it.copy(lastError = extractErrorMessage(t, "Failed to initialize Orbit native core"))
                }
            }
        }
    }

    internal fun extractErrorMessage(t: Throwable, fallback: String): String = when (t) {
        is FfiOrbitException.Core -> t.detail
        else -> t.message?.takeIf { it.isNotBlank() } ?: fallback
    }

    private fun handleCoreEvent(event: FfiCoreEvent) {
        val cur = _state.value
        when (event) {
            is FfiCoreEvent.FleetChanged -> {
                reloadFleetInternal()
                _state.value.selectedHostId?.let { reloadHostDetailInternal(it) }
            }
            is FfiCoreEvent.HostChanged -> {
                val nowMs = android.os.SystemClock.elapsedRealtime()
                val latestState = _state.value
                val isSelectedStreaming = event.hostId == latestState.selectedHostId &&
                    (latestState.activeAgent?.isForegroundRunning() == true)
                val lastMs = lastHostChangedHandledMs[event.hostId] ?: 0L
                val minIntervalMs = if (isSelectedStreaming) 300L else 0L
                val elapsed = nowMs - lastMs
                if (minIntervalMs > 0L && elapsed < minIntervalMs) {
                    if (!pendingHostChangedJobs.containsKey(event.hostId)) {
                        val waitMs = (minIntervalMs - elapsed).coerceAtLeast(16L)
                        val hostId = event.hostId
                        val job = viewModelScope.launch(coreEventDispatcher) {
                            delay(waitMs)
                            pendingHostChangedJobs.remove(hostId)
                            lastHostChangedHandledMs[hostId] = android.os.SystemClock.elapsedRealtime()
                            reloadFleetInternal()
                            if (hostId == _state.value.selectedHostId) {
                                reloadHostDetailInternal(hostId)
                            } else {
                                checkHostNotifications(hostId)
                            }
                            _hostChangeEvents.tryEmit(hostId)
                        }
                        pendingHostChangedJobs[hostId] = job
                    }
                } else {
                    pendingHostChangedJobs.remove(event.hostId)?.cancel()
                    lastHostChangedHandledMs[event.hostId] = nowMs
                    reloadFleetInternal()
                    if (event.hostId == latestState.selectedHostId) {
                        reloadHostDetailInternal(event.hostId)
                    } else {
                        checkHostNotifications(event.hostId)
                    }
                    _hostChangeEvents.tryEmit(event.hostId)
                }
            }
            is FfiCoreEvent.TimelineChanged -> {
                val latest = _state.value
                if (event.hostId == latest.selectedHostId && event.agentId == latest.selectedAgentId) {
                    reloadStageInternal(event.hostId, event.agentId)
                } else {
                    val queueKey = agentQueueKey(event.hostId, event.agentId)
                    if (latest.queuedPromptsByAgent[queueKey]?.isNotEmpty() == true) {
                        val bgDelta = runCatching {
                            core?.agentStageDelta(event.hostId, event.agentId, 0uL)
                        }.getOrNull()
                        if (bgDelta != null) {
                            val ag = bgDelta.agent
                            val busy = (ag?.isForegroundRunning() == true) ||
                                (ag?.isAwaitingPermission == true)
                            val holdingSettle = (ag?.isBackgroundWaiting() == true) ||
                                (ag?.isSessionInFlight() == true)
                            if (busy) {
                                runningAgentKeys.add(queueKey)
                            } else if (!holdingSettle && runningAgentKeys.remove(queueKey)) {
                                drainNextQueuedPromptIfSettled(event.hostId, event.agentId)
                            }
                        }
                    }
                }
                _timelineChangeEvents.tryEmit(event.hostId to event.agentId)
            }
            is FfiCoreEvent.GitChanged -> {
                val latest = _state.value
                if (event.hostId == latest.selectedHostId) {
                    val activeCwd = latest.activeCwd
                    val review = runCatching {
                        core?.gitReview(event.hostId, activeCwd, null)
                    }.getOrNull()
                    val files = runCatching {
                        core?.workspaceFiles(event.hostId, activeCwd)
                    }.getOrNull()
                    _state.update { prev ->
                        prev.copy(
                            gitReview = review ?: prev.gitReview,
                            workspaceFiles = files ?: prev.workspaceFiles,
                        )
                    }
                }
            }
            is FfiCoreEvent.TerminalChanged -> {
                if (event.hostId == cur.selectedHostId) {
                    val scr = runCatching { core?.terminalScreen(event.hostId) }.getOrNull()
                    _state.update { it.copy(terminalScreen = scr) }
                }
            }
            is FfiCoreEvent.ComposerDraftChanged -> {
                handleRemoteComposerDraftChanged(event.hostId, event.scopeKey)
            }
            is FfiCoreEvent.UiPreferencesChanged -> {
                hydrateUiPreferencesInternal()
            }
        }
    }

    private fun composerScopeKey(hostId: String?, agentId: String?, isNewSession: Boolean): String? =
        buildComposerScopeKey(hostId, agentId, isNewSession)

    private fun currentLiveComposerDraftConfig(composer: ComposerDraftState): FfiComposerDraftConfig =
        FfiComposerDraftConfig(
            provider = composer.provider,
            acpAgentId = null,
            model = composer.model,
            effort = composer.effort,
            fastMode = composer.fastMode,
            mode = OrbitFormatters.normalizeSessionMode(composer.mode),
        )

    private fun publishLiveComposerDraft(
        hostId: String?,
        agentId: String?,
        isNewSession: Boolean,
        text: String,
        composer: ComposerDraftState,
        immediate: Boolean,
    ) {
        val cleanHost = hostId?.trim().orEmpty()
        if (cleanHost.isEmpty()) return
        val isDraft = isNewSession || agentId.isNullOrBlank()
        val wireScope = if (isDraft) "__draft__" else agentId!!.trim()
        val cfg = if (isDraft) currentLiveComposerDraftConfig(composer) else null
        viewModelScope.launch(draftSyncDispatcher) {
            runCatching {
                core?.syncComposerDraft(cleanHost, wireScope, text, cfg, immediate)
            }
        }
    }

    private val remoteSyncedComposerScopesByHost: ConcurrentHashMap<String, MutableSet<String>> =
        ConcurrentHashMap()

    private fun handleRemoteComposerDraftChanged(hostId: String, scopeKey: String) {
        val activeCore = core ?: return
        val cleanHost = hostId.trim()
        val cleanScope = scopeKey.trim()
        if (cleanHost.isEmpty() || cleanScope.isEmpty()) return
        if (cleanScope == "*") {
            val drafts = runCatching { activeCore.listSyncedComposerDrafts(cleanHost) }.getOrNull().orEmpty()
            val liveScopes: MutableSet<String> = ConcurrentHashMap.newKeySet()
            drafts.forEach { d ->
                val s = d.scopeKey.trim()
                if (s.isNotEmpty()) liveScopes.add(s)
                applyRemoteSyncedComposerDraft(cleanHost, d)
            }
            val prevScopes = remoteSyncedComposerScopesByHost.put(cleanHost, liveScopes)
            prevScopes?.forEach { prev ->
                if (prev !in liveScopes) {
                    applyRemoteClearedComposerDraft(cleanHost, prev)
                }
            }
            val hostPrefix = "$cleanHost::"
            composerDraftsByScope.keys.toList().forEach { mapKey ->
                if (mapKey.startsWith(hostPrefix)) {
                    val scopePart = mapKey.removePrefix(hostPrefix)
                    if (!scopePart.startsWith("opt_") && scopePart !in liveScopes) {
                        applyRemoteClearedComposerDraft(cleanHost, scopePart)
                    }
                }
            }
            return
        }
        val draft = runCatching { activeCore.syncedComposerDraft(cleanHost, cleanScope) }.getOrNull()
        if (draft != null) {
            remoteSyncedComposerScopesByHost
                .computeIfAbsent(cleanHost) { ConcurrentHashMap.newKeySet() }
                .add(cleanScope)
            applyRemoteSyncedComposerDraft(cleanHost, draft)
        } else {
            remoteSyncedComposerScopesByHost[cleanHost]?.remove(cleanScope)
            applyRemoteClearedComposerDraft(cleanHost, cleanScope)
        }
    }

    private fun applyRemoteClearedComposerDraft(hostId: String, scopeKey: String) {
        val cleanHost = hostId.trim()
        val wireScope = scopeKey.trim()
        if (cleanHost.isEmpty() || wireScope.isEmpty()) return
        val mapKey = "$cleanHost::$wireScope"
        composerDraftsByScope.remove(mapKey)
        _state.update { prev ->
            if (prev.selectedHostId != cleanHost) return@update prev
            val isDraft = prev.isNewSessionMode || prev.selectedAgentId.isNullOrBlank()
            val matchesActive = (wireScope == "__draft__" && isDraft) ||
                (!isDraft && prev.selectedAgentId == wireScope)
            if (!matchesActive || prev.composer.text.isEmpty()) return@update prev
            prev.copy(composer = prev.composer.copy(text = ""))
        }
    }

    private fun applyRemoteSyncedComposerDraft(hostId: String, draft: FfiComposerDraftState) {
        val cleanHost = hostId.trim()
        val wireScope = draft.scopeKey.trim()
        if (cleanHost.isEmpty() || wireScope.isEmpty()) return
        val mapKey = "$cleanHost::$wireScope"
        if (draft.text.isEmpty()) {
            composerDraftsByScope.remove(mapKey)
        } else {
            composerDraftsByScope[mapKey] = draft.text
        }
        _state.update { prev ->
            if (prev.selectedHostId != cleanHost) return@update prev
            val isDraft = prev.isNewSessionMode || prev.selectedAgentId.isNullOrBlank()
            val matchesActive = (wireScope == "__draft__" && isDraft) ||
                (!isDraft && prev.selectedAgentId == wireScope)
            if (!matchesActive) return@update prev
            var nextComposer = if (prev.composer.text != draft.text) {
                prev.composer.copy(text = draft.text)
            } else {
                prev.composer
            }
            val cfg = draft.config
            if (wireScope == "__draft__" && cfg != null) {
                val nextProvider = cfg.provider ?: nextComposer.provider
                val nextMode = cfg.mode?.let { OrbitFormatters.normalizeSessionMode(it) } ?: nextComposer.mode
                hasUserCustomizedDraftModel = true
                draftSelectionsByProvider[nextProvider] = Pair(cfg.model, cfg.effort)
                nextComposer = nextComposer.copy(
                    provider = nextProvider,
                    model = cfg.model,
                    effort = cfg.effort,
                    fastMode = cfg.fastMode ?: nextComposer.fastMode,
                    mode = nextMode,
                )
            }
            if (nextComposer == prev.composer) prev else prev.copy(composer = nextComposer)
        }
    }

    private fun hydrateRemoteSyncedComposerDraft(hostId: String?, agentId: String?, isNewSession: Boolean) {
        val cleanHost = hostId?.trim().orEmpty()
        if (cleanHost.isEmpty()) return
        val wireScope = if (isNewSession || agentId.isNullOrBlank()) "__draft__" else agentId.trim()
        val draft = runCatching { core?.syncedComposerDraft(cleanHost, wireScope) }.getOrNull() ?: return
        if (draft.updatedAtMs > 0L) {
            applyRemoteSyncedComposerDraft(cleanHost, draft)
        }
    }

    fun onAppForeground() {
        isAppInForeground = true
        if (!wasBackgrounded.compareAndSet(true, false)) return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.onAppForeground() }
            reloadFleetInternal()
            _state.value.selectedHostId?.let { reloadHostDetailInternal(it) }
        }
    }

    fun onAppBackground() {
        isAppInForeground = false
        wasBackgrounded.set(true)
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.onAppBackground() }
        }
    }

    fun setAppearanceMode(mode: OrbitAppearanceMode) {
        prefs.edit().putString(KEY_APPEARANCE, mode.name).apply()
        _state.update { it.copy(appearanceMode = mode) }
        val wireTheme = when (mode) {
            OrbitAppearanceMode.LIGHT -> "light"
            OrbitAppearanceMode.DARK -> "dark"
            OrbitAppearanceMode.SYSTEM -> "system"
        }
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(themeMode = wireTheme))
    }

    fun togglePermanentDrawerCollapsed() {
        setPermanentDrawerCollapsed(!_state.value.isPermanentDrawerCollapsed)
    }

    fun setPermanentDrawerCollapsed(collapsed: Boolean) {
        prefs.edit().putBoolean(KEY_DRAWER_COLLAPSED, collapsed).apply()
        _state.update { it.copy(isPermanentDrawerCollapsed = collapsed) }
    }

    fun setDraftUseWorktree(useWorktree: Boolean) {
        prefs.edit().putBoolean(KEY_DRAFT_USE_WORKTREE, useWorktree).apply()
        _state.update { it.copy(draftUseWorktree = useWorktree) }
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(defaultUseWorktree = useWorktree))
    }

    fun setActiveTurnSendBehavior(rawSlug: String) {
        val normalized = normalizeSendBehaviorSlug(rawSlug)
        saveSendBehaviorSlug(getApplication(), normalized)
        _state.update { it.copy(activeTurnSendBehavior = normalized) }
        val ffiBehavior = if (normalized == "steer") {
            FfiActiveTurnSendBehavior.STEER
        } else {
            FfiActiveTurnSendBehavior.QUEUE
        }
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(activeTurnSendBehavior = ffiBehavior))
    }

    fun setStepDisplayMode(mode: FfiStepDisplayMode) {
        prefs.edit().putString(KEY_STEP_DISPLAY_MODE_PREF, mode.toStorageSlug()).apply()
        _state.update {
            it.copy(
                stepDisplayMode = mode,
                coalesceExploration = mode.toCoalesceExploration(),
            )
        }
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(stepDisplayMode = mode))
    }

    fun setCoalesceExploration(enabled: Boolean) {
        val next = resolveCoalesceExplorationToggle(_state.value.stepDisplayMode, enabled)
        setStepDisplayMode(next)
    }

    fun dismissGoalInShelf(goalId: String) {
        val clean = goalId.trim()
        if (clean.isEmpty()) return
        _state.update { prev ->
            val merged = (prev.dismissedGoalIds.filter { it != clean } + clean).takeLast(64)
            prev.copy(dismissedGoalIds = merged)
        }
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(dismissedGoalIdsAdd = listOf(clean)))
    }

    fun updateDrawerSearchQuery(query: String) {
        _state.update { it.copy(drawerSearchQuery = query) }
        viewModelScope.launch(Dispatchers.IO) {
            refreshSidebarInternal()
        }
    }

    fun setSidebarProjectSort(sort: OrbitSidebarProjectSort) {
        _state.update { it.copy(sidebarProjectSort = sort) }
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(sidebarSortMode = sort.toFfi()))
        viewModelScope.launch(Dispatchers.IO) {
            refreshSidebarInternal()
        }
    }

    fun setSidebarThreadFilter(filter: OrbitSidebarThreadFilter) {
        _state.update { it.copy(sidebarThreadFilter = filter) }
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(sidebarFilterMode = filter.toFfi()))
        viewModelScope.launch(Dispatchers.IO) {
            refreshSidebarInternal()
        }
    }

    fun toggleProjectCollapsed(projectId: String) {
        var nextCollapsed = true
        _state.update { prev ->
            val next = if (prev.collapsedProjectIds.contains(projectId)) {
                nextCollapsed = false
                prev.collapsedProjectIds - projectId
            } else {
                nextCollapsed = true
                prev.collapsedProjectIds + projectId
            }
            prev.copy(collapsedProjectIds = next)
        }
        updateUiPreferencesPatch(
            FfiClientUiPreferencesPatch(collapsedProjectIds = mapOf(projectId to nextCollapsed)),
        )
    }

    fun toggleWorkspaceCollapsed(workspaceId: String) {
        var nextCollapsed = true
        _state.update { prev ->
            val next = if (prev.collapsedWorkspaceIds.contains(workspaceId)) {
                nextCollapsed = false
                prev.collapsedWorkspaceIds - workspaceId
            } else {
                nextCollapsed = true
                prev.collapsedWorkspaceIds + workspaceId
            }
            prev.copy(collapsedWorkspaceIds = next)
        }
        updateUiPreferencesPatch(
            FfiClientUiPreferencesPatch(collapsedWorkspaceIds = mapOf(workspaceId to nextCollapsed)),
        )
    }

    private fun seedLegacyUiPreferencesInternal(instance: OrbitMobileCore) {
        val app = getApplication<Application>()
        val settingsPrefs = app.getSharedPreferences(ORBIT_SETTINGS_PREFS_NAME, Context.MODE_PRIVATE)
        val seedTheme = if (prefs.contains(KEY_APPEARANCE)) {
            when (OrbitAppearanceMode.fromStorage(prefs.getString(KEY_APPEARANCE, null))) {
                OrbitAppearanceMode.LIGHT -> "light"
                OrbitAppearanceMode.DARK -> "dark"
                OrbitAppearanceMode.SYSTEM -> "system"
            }
        } else {
            null
        }
        val seedWorktree = if (prefs.contains(KEY_DRAFT_USE_WORKTREE)) {
            prefs.getBoolean(KEY_DRAFT_USE_WORKTREE, false)
        } else {
            null
        }
        val seedMode = if (hasSavedDefaultPermissionMode(app)) {
            when (OrbitFormatters.normalizeSessionMode(loadSavedDefaultPermissionMode(app))) {
                FfiSessionMode.Auto -> "auto"
                FfiSessionMode.AcceptEdits -> "accept_edits"
                FfiSessionMode.FullAccess -> "full_access"
                else -> "default"
            }
        } else {
            null
        }
        val seedSendBehavior = if (settingsPrefs.contains(KEY_ACTIVE_TURN_SEND_BEHAVIOR)) {
            if (loadSavedSendBehaviorSlug(app) == "steer") {
                FfiActiveTurnSendBehavior.STEER
            } else {
                FfiActiveTurnSendBehavior.QUEUE
            }
        } else {
            null
        }
        val seedStepDisplayMode = if (
            prefs.contains(KEY_STEP_DISPLAY_MODE_PREF) ||
            prefs.contains(KEY_LEGACY_COALESCE_EXPLORATION_PREF)
        ) {
            loadSavedStepDisplayMode(prefs)
        } else {
            null
        }
        if (seedTheme != null || seedWorktree != null || seedMode != null || seedSendBehavior != null || seedStepDisplayMode != null) {
            runCatching {
                instance.seedUiPreferences(
                    FfiClientUiPreferencesPatch(
                        themeMode = seedTheme,
                        defaultUseWorktree = seedWorktree,
                        defaultSessionMode = seedMode,
                        activeTurnSendBehavior = seedSendBehavior,
                        stepDisplayMode = seedStepDisplayMode,
                    ),
                )
            }
        }
    }

    private fun hydrateUiPreferencesInternal(
        instanceOverride: OrbitMobileCore? = null,
        refreshSidebarAfter: Boolean = true,
    ) {
        val activeCore = instanceOverride ?: core ?: return
        val uiPrefs = runCatching { activeCore.uiPreferences() }.getOrNull() ?: return
        applyUiPreferences(uiPrefs, refreshSidebarAfter)
    }

    private fun applyUiPreferences(
        uiPrefs: FfiClientUiPreferences,
        refreshSidebarAfter: Boolean,
    ) {
        if (uiPrefs.updatedAtMs <= 0L) return
        val app = getApplication<Application>()
        val nextSort = OrbitSidebarProjectSort.fromFfi(uiPrefs.sidebarSortMode)
        val nextFilter = OrbitSidebarThreadFilter.fromFfi(uiPrefs.sidebarFilterMode)
        val nextCollapsedProjects = uiPrefs.collapsedProjectIds.toSet()
        val nextCollapsedWorkspaces = uiPrefs.collapsedWorkspaceIds.toSet()
        val nextSendSlug = when (uiPrefs.activeTurnSendBehavior) {
            FfiActiveTurnSendBehavior.STEER -> "steer"
            FfiActiveTurnSendBehavior.QUEUE -> "queue"
        }
        val nextTheme = when (uiPrefs.themeMode.trim().lowercase()) {
            "light" -> OrbitAppearanceMode.LIGHT
            "dark" -> OrbitAppearanceMode.DARK
            "system" -> OrbitAppearanceMode.SYSTEM
            else -> _state.value.appearanceMode
        }
        val nextDefaultMode: FfiSessionMode? = when (uiPrefs.defaultSessionMode.trim().lowercase()) {
            "default" -> FfiSessionMode.Default
            "auto" -> FfiSessionMode.Auto
            "accept_edits" -> FfiSessionMode.AcceptEdits
            "full_access" -> FfiSessionMode.FullAccess
            else -> null
        }

        val nextStepDisplayMode = uiPrefs.stepDisplayMode

        prefs.edit()
            .putString(KEY_APPEARANCE, nextTheme.name)
            .putBoolean(KEY_DRAFT_USE_WORKTREE, uiPrefs.defaultUseWorktree)
            .putString(KEY_STEP_DISPLAY_MODE_PREF, nextStepDisplayMode.toStorageSlug())
            .apply()
        saveSendBehaviorSlug(app, nextSendSlug)
        if (nextDefaultMode != null) {
            saveDefaultPermissionMode(app, nextDefaultMode)
        }

        var sidebarChanged = false
        _state.update { prev ->
            sidebarChanged = prev.sidebarProjectSort != nextSort ||
                prev.sidebarThreadFilter != nextFilter ||
                prev.collapsedProjectIds != nextCollapsedProjects ||
                prev.collapsedWorkspaceIds != nextCollapsedWorkspaces
            val mergedDismissed = if (uiPrefs.dismissedGoalIds.isEmpty()) {
                prev.dismissedGoalIds
            } else {
                (prev.dismissedGoalIds + uiPrefs.dismissedGoalIds).distinct().takeLast(64)
            }
            val nextComposer = if (
                nextDefaultMode != null &&
                (prev.isNewSessionMode || prev.selectedAgentId == null)
            ) {
                prev.composer.copy(mode = nextDefaultMode)
            } else {
                prev.composer
            }
            prev.copy(
                appearanceMode = nextTheme,
                draftUseWorktree = uiPrefs.defaultUseWorktree,
                sidebarProjectSort = nextSort,
                sidebarThreadFilter = nextFilter,
                collapsedProjectIds = nextCollapsedProjects,
                collapsedWorkspaceIds = nextCollapsedWorkspaces,
                stepDisplayMode = nextStepDisplayMode,
                coalesceExploration = nextStepDisplayMode.toCoalesceExploration(),
                activeTurnSendBehavior = nextSendSlug,
                dismissedGoalIds = mergedDismissed,
                composer = nextComposer,
            )
        }
        if (refreshSidebarAfter && sidebarChanged) {
            refreshSidebarInternal()
        }
    }

    private fun updateUiPreferencesPatch(patch: FfiClientUiPreferencesPatch) {
        viewModelScope.launch(Dispatchers.IO) {
            val activeCore = core ?: coreReady.await() ?: return@launch
            runCatching { activeCore.updateUiPreferences(patch) }
        }
    }

    fun togglePinThread(hostId: String, agentId: String) {
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.togglePinAgent(hostId, agentId) }
            refreshSidebarInternal()
        }
    }

    fun markAgentUnread(hostId: String, agentId: String) {
        lastMarkedSeenByAgent.remove(agentQueueKey(hostId, agentId))
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.markAgentUnread(hostId, agentId) }
            refreshSidebarInternal()
        }
    }

    fun consumeHarnessSheetTarget() {
        _state.update { it.copy(harnessSheetTarget = null) }
    }

    fun consumePendingPtyCommand(): String? {
        val cmd = _state.value.pendingPtyCommand
        if (cmd != null) {
            _state.update { it.copy(pendingPtyCommand = null) }
        }
        return cmd
    }

    fun applyLaunchIntent(intent: Intent?) {
        if (intent == null) return

        // 1. Deep-link pairing URI (`orbit://pair...`)
        if (intent.action == Intent.ACTION_VIEW) {
            intent.dataString?.let { handleDeepLinkUri(it) }
        }

        // Debug/automation launch extras are strictly restricted to debug builds so third-party apps
        // cannot inject PTY commands or UI state into the exported MainActivity in release builds.
        if (intent.hasExtra("google.message_id") || intent.hasExtra("gcm.message_id")) {
            val fields = listOf("event_kind", "host_id", "agent_id", "deep_link", "kind")
                .mapNotNull { key -> intent.getStringExtra(key)?.let { key to it } }.toMap()
            OrbitPushRouter.parsePayload(fields)?.let { handleDeepLinkUri(it.deepLink) }
        }
        if (!BuildConfig.DEBUG) return

        // 2. Immediate zero-flash theme (`--es orbit_theme <system|light|dark>`)
        intent.getStringExtra(EXTRA_THEME)?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }?.let { rawTheme ->
            setAppearanceMode(OrbitAppearanceMode.fromStorage(rawTheme))
        }

        // 3. Auto-select latest session (`--ez orbit_select_latest true`)
        if (intent.hasExtra(EXTRA_SELECT_LATEST)) {
            val selectLatest = intent.getBooleanExtra(EXTRA_SELECT_LATEST, false)
            if (selectLatest) {
                pendingSelectLatestSession = true
                val existingLatest = _state.value.hostDetail?.agents
                    ?.maxByOrNull { it.updatedAtRfc3339 }
                    ?: _state.value.hostDetail?.agents?.firstOrNull()
                if (existingLatest != null) {
                    pendingSelectLatestSession = false
                    selectAgent(existingLatest.agentId)
                } else {
                    _state.update { it.copy(isNewSessionMode = false) }
                }
            }
        }

        // 4. Pair host URI (`--es orbit_pair_uri <uri>`)
        intent.getStringExtra(EXTRA_PAIR_URI)?.trim()?.takeIf { it.isNotEmpty() }?.let { uri ->
            pairHost(uri)
        }

        // 5. Drawer search query (`--es orbit_drawer_search <query>`)
        val drawerSearchExtra = intent.getStringExtra(EXTRA_DRAWER_SEARCH)
        if (drawerSearchExtra != null) {
            _state.update {
                it.copy(
                    drawerSearchQuery = drawerSearchExtra,
                    harnessRequestId = it.harnessRequestId + 1L,
                    harnessSheetTarget = "drawer",
                )
            }
        }

        // 6. Demo composer text (`--es orbit_demo_composer <text>`)
        if (intent.hasExtra(EXTRA_DEMO_COMPOSER)) {
            val demoText = intent.getStringExtra(EXTRA_DEMO_COMPOSER).orEmpty()
            _state.update { prev ->
                prev.copy(composer = prev.composer.copy(text = demoText))
            }
        }

        // 7. Demo approval & question cards (`--ez orbit_demo_approval` / `--ez orbit_demo_question`)
        if (intent.hasExtra(EXTRA_DEMO_APPROVAL)) {
            val enabled = intent.getBooleanExtra(EXTRA_DEMO_APPROVAL, false)
            val perms = if (enabled) listOf(buildDemoPermissionRequest()) else emptyList()
            _state.update { it.copy(demoPermissions = perms) }
        }
        if (intent.hasExtra(EXTRA_DEMO_QUESTION)) {
            val enabled = intent.getBooleanExtra(EXTRA_DEMO_QUESTION, false)
            val questions = if (enabled) listOf(buildDemoQuestionRequest()) else emptyList()
            _state.update { it.copy(demoQuestions = questions) }
        }

        // 8. PTY command (`--es orbit_pty_cmd <cmd>`) & sheet target (`--es orbit_open_sheet <...>`)
        val ptyCmd = intent.getStringExtra(EXTRA_PTY_CMD)?.takeIf { it.isNotBlank() }
        val explicitSheet = intent.getStringExtra(EXTRA_OPEN_SHEET)?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        if (ptyCmd != null || explicitSheet != null) {
            val resolvedSheet = explicitSheet ?: if (ptyCmd != null) "pty" else null
            _state.update { prev ->
                prev.copy(
                    pendingPtyCommand = ptyCmd ?: prev.pendingPtyCommand,
                    harnessRequestId = prev.harnessRequestId + 1L,
                    harnessSheetTarget = resolvedSheet ?: prev.harnessSheetTarget,
                )
            }
        }
    }

    private fun buildDemoPermissionRequest(): FfiTimelineItem.PermissionRequest =
        FfiTimelineItem.PermissionRequest(
            seq = 900_001uL,
            requestId = "demo_perm_cargo_test",
            title = "Run Shell Command",
            commandOrPath = "cargo test --workspace --release",
            detail = FfiToolCallDetail.Shell(
                command = "cargo test --workspace --release",
                cwd = "~/Code/orbit",
                exitCode = null,
                outputPreview = null,
            ),
            allowedDecisions = listOf("allow", "allow_session", "deny"),
            resolvedDecision = null,
            guardianAssessment = null,
            planApproval = null,
            diffFiles = emptyList(),
            timestampMs = System.currentTimeMillis(),
        )

    private fun buildDemoQuestionRequest(): FfiTimelineItem.QuestionRequest =
        FfiTimelineItem.QuestionRequest(
            seq = 900_002uL,
            requestId = "demo_question_arch",
            questions = listOf(
                FfiQuestionItem(
                    id = "q_transport",
                    header = "Architecture Decision",
                    question = "Which transport fallback policy should this session use for remote verification?",
                    options = listOf(
                        "(Recommended) Auto — Direct LAN with Noise NK relay fallback",
                        "SSH Tunnel — Loopback port forward only",
                        "Relay Only — Strict zero-knowledge E2EE relay",
                    ),
                    isMultiSelect = false,
                )
            ),
            resolvedAnswers = null,
            timestampMs = System.currentTimeMillis(),
        )

    fun dismissError() {
        _state.update { it.copy(lastError = null) }
    }

    fun clearToast() {
        _state.update { it.copy(toastMessage = null) }
    }

    fun showToast(msg: String) {
        postToast(msg)
    }

    private fun postToast(msg: String) {
        _state.update { it.copy(toastMessage = msg) }
    }

    fun handleDeepLinkUri(uriString: String?) {
        val disposition = OrbitDeepLinkSecurityPolicy.resolveExternalAction(uriString) ?: run {
            val trimmed = uriString?.trim().orEmpty()
            if (trimmed.startsWith("orbit://open", ignoreCase = true)) {
                postToast("Invalid session link")
            }
            return
        }
        when (disposition) {
            is ExternalDeepLinkDisposition.RequireConfirmation -> {
                _state.update { it.copy(pendingDeepLinkConfirmation = disposition.confirmation) }
            }
            is ExternalDeepLinkDisposition.ImmediateNavigate -> when (val action = disposition.action) {
                is OrbitDeepLinkAction.OpenThread -> openThreadFromDeepLink(action.hostId, action.agentId)
                is OrbitDeepLinkAction.OpenHost -> openHostFromDeepLink(action.hostId, action.eventKind)
                is OrbitDeepLinkAction.PairHost,
                is OrbitDeepLinkAction.ImportDeviceLink -> Unit
            }
        }
    }

    fun confirmPendingDeepLink() {
        var confirmed: PendingDeepLinkConfirmation? = null
        _state.update { prev ->
            confirmed = prev.pendingDeepLinkConfirmation
            prev.copy(pendingDeepLinkConfirmation = null)
        }
        val pending = confirmed ?: return
        when (pending.kind) {
            PendingDeepLinkKind.PAIR_HOST -> pairHost(pending.uri)
            PendingDeepLinkKind.IMPORT_CLOUD_SYNC_DEVICE_LINK -> importCloudSyncDeviceLinkUri(pending.uri)
        }
    }

    fun dismissPendingDeepLink() {
        _state.update { it.copy(pendingDeepLinkConfirmation = null) }
    }

    private fun openHostFromDeepLink(hostId: String, kind: dev.orbit.android.notifications.OrbitPushEventKind?) {
        viewModelScope.launch(Dispatchers.IO) {
            val readyCore = core ?: coreReady.await() ?: return@launch
            reloadFleetInternal()
            val known = _state.value.hosts.any { it.hostId == hostId }
            if (!known) {
                postToast("Host not found")
                return@launch
            }
            pendingDeepLink = null
            selectHost(hostId)
            if (kind in setOf(dev.orbit.android.notifications.OrbitPushEventKind.GOAL_FINISHED,
                    dev.orbit.android.notifications.OrbitPushEventKind.TIMER_FIRED)) requestSheet("automations")
            else openGlobalOverview()
        }
    }

    fun openThreadFromDeepLink(hostId: String, agentId: String) {
        viewModelScope.launch(Dispatchers.IO) {
            val readyCore = core ?: coreReady.await() ?: return@launch
            reloadFleetInternal()
            val knownHost = _state.value.hosts.any { it.hostId == hostId }
            if (!knownHost) {
                pendingDeepLink = null
                postToast("Host not found")
                return@launch
            }
            pendingDeepLink = hostId to agentId
            prefs.edit().putString(KEY_LAST_HOST_ID, hostId).apply()
            _state.update { prev ->
                prev.copy(
                    selectedHostId = hostId,
                    hostSelectionEpoch = prev.nextHostSelectionEpoch(hostId),
                    showGlobalOverview = false,
                    hostDetail = prev.hostDetail?.takeIf { it.host.hostId == hostId },
                    workspaceFiles = if (prev.selectedHostId == hostId) prev.workspaceFiles else emptyList(),
                    gitReview = null,
                    terminalScreen = null,
                    pushDevicesSnapshot = null,
                    agentStage = null,
                    contextOccupancy = prev.contextOccupancy?.takeIf { prev.selectedHostId == hostId && it.agentId == agentId },
                    usageInsights = prev.usageInsights?.takeIf { prev.selectedHostId == hostId },
                    selectedAgentId = agentId,
                    isNewSessionMode = false,
                    lastError = null,
                )
            }
            connectHostIfDisconnected(readyCore, hostId)
            reloadHostDetailInternal(hostId)
            // `reloadHostDetailInternal` already opens and loads the stage when the deep-link target matches.
            val stillPending = pendingDeepLink == (hostId to agentId)
            val hasAgent = _state.value.hostDetail?.agents?.any { it.agentId == agentId } == true
            if (stillPending && hasAgent) {
                pendingDeepLink = null
                runCatching { readyCore.openAgentTimeline(hostId, agentId) }
                reloadStageInternal(hostId, agentId)
            }
            refreshSidebarInternal()
        }
    }

    fun consumePendingSheetTrigger() {
        _state.update { it.copy(pendingSheetTrigger = null) }
    }

    fun requestSheet(target: String) {
        _state.update {
            it.copy(
                pendingSheetTriggerId = it.pendingSheetTriggerId + 1L,
                pendingSheetTrigger = target,
            )
        }
    }

    fun reloadFleet() {
        viewModelScope.launch(Dispatchers.IO) {
            reloadFleetInternal()
        }
    }

    private fun refreshSidebarInternal() {
        val instance = core ?: return
        val cur = _state.value
        val req = FfiFleetSidebarRequest(
            sort = cur.sidebarProjectSort.toFfi(),
            filter = cur.sidebarThreadFilter.toFfi(),
            query = cur.drawerSearchQuery,
            activeHostId = cur.selectedHostId,
            activeAgentId = if (cur.isNewSessionMode) null else cur.selectedAgentId,
            activeCwd = cur.activeCwd,
        )
        val sidebar = runCatching { instance.fleetSidebarRequest(req) }.getOrNull() ?: return
        val primaryRouterHostId = cur.routerHosts
            .firstOrNull { it.activeRouterAgentId != null && it.online }?.hostId
            ?: cur.routerHosts.firstOrNull { it.routerEnabled && it.online }?.hostId
        val briefing = runCatching { instance.personalAgentBriefing(primaryRouterHostId) }.getOrNull()
        _state.update {
            it.copy(
                sidebarView = sidebar,
                personalAgentNeedsYouCount = briefing?.counts?.needsYou ?: it.personalAgentNeedsYouCount,
                personalAgentRunningCount = briefing?.counts?.running ?: it.personalAgentRunningCount,
            )
        }
    }

    private fun reloadFleetInternal() {
        val snap = runCatching { core?.fleetOverview() }.getOrNull() ?: return
        val savedHostId = prefs.getString(KEY_LAST_HOST_ID, null)
        _state.update { prev ->
            val currentValid = prev.selectedHostId?.takeIf { id -> snap.hosts.any { it.hostId == id } }
            val fallbackSaved = savedHostId?.takeIf { id -> snap.hosts.any { it.hostId == id } }
            val nextHostId = currentValid ?: fallbackSaved ?: snap.hosts.firstOrNull()?.hostId
            val activeHostIds = snap.hosts.mapTo(HashSet()) { it.hostId }
            prev.copy(
                hosts = snap.hosts,
                projects = snap.projects,
                totalPendingApprovals = snap.totalPendingApprovals,
                selectedHostId = nextHostId,
                hostSelectionEpoch = prev.nextHostSelectionEpoch(nextHostId),
                hostDetailsByHostId = prev.hostDetailsByHostId.filterKeys { it in activeHostIds },
            )
        }
        val cachedDetails = _state.value.hostDetailsByHostId
        snap.hosts.forEach { host ->
            if (!cachedDetails.containsKey(host.hostId)) {
                refreshCachedHostDetailInternal(host.hostId)
            }
        }
        refreshSidebarInternal()
    }

    private fun pureCatalogFor(detail: FfiHostDetail, provider: FfiProviderKind): FfiProviderModelCatalog? =
        detail.providerCatalogs.firstOrNull { it.provider == provider }
            ?: cachedFallbackCatalogs.firstOrNull { it.provider == provider }

    private fun pureResolveEffortForSpec(
        spec: FfiProviderModelSpec?,
        desired: FfiReasoningEffort?,
        catalogDefault: FfiReasoningEffort?,
    ): FfiReasoningEffort? {
        val supported = spec?.thinkingOptions?.map { it.effort }.orEmpty()
        if (supported.isEmpty()) return null
        if (desired != null && desired in supported) return desired
        val modelDefault = spec?.defaultEffort
        if (modelDefault != null && modelDefault in supported) return modelDefault
        if (catalogDefault != null && catalogDefault in supported) return catalogDefault
        return supported.firstOrNull()
    }

    private fun reloadHostDetailInternal(hostId: String) {
        val detail = runCatching { core?.hostDetail(hostId) }.getOrNull() ?: return
        val preState = _state.value
        if (preState.selectedHostId != hostId) return
        val preHostDetail = preState.hostDetail?.takeIf { it.host.hostId == hostId }
        if (preHostDetail != null && detail.revision < preHostDetail.revision) {
            return
        }

        val latestAgentByTime = detail.agents.maxByOrNull { it.updatedAtRfc3339 }
            ?: detail.agents.firstOrNull()
        val shouldForceLatest = pendingSelectLatestSession && latestAgentByTime != null
        var autoOpenedLatestAgentId: String? = null
        var deepLinkMissingToast = false
        if (shouldForceLatest) {
            pendingSelectLatestSession = false
            autoOpenedLatestAgentId = latestAgentByTime?.agentId
        }
        val isHostOnline = detail.host.connectionState == FfiConnectionState.ONLINE_DIRECT ||
            detail.host.connectionState == FfiConnectionState.ONLINE_RELAY
        val activeDeepLink = pendingDeepLink?.takeIf { it.first == hostId }
        val deepLinkAgentId = activeDeepLink?.second
        val deepLinkMatched = deepLinkAgentId != null &&
            detail.agents.any { it.agentId == deepLinkAgentId }
        if (deepLinkMatched) {
            if (pendingDeepLink == activeDeepLink) {
                pendingDeepLink = null
            }
            autoOpenedLatestAgentId = deepLinkAgentId
        } else if (deepLinkAgentId != null &&
            isHostOnline &&
            detail.revision > 0uL &&
            detail.host.agentCount <= detail.agents.size.toUInt()
        ) {
            if (pendingDeepLink == activeDeepLink) {
                pendingDeepLink = null
            }
            deepLinkMissingToast = true
        }

        detail.replacedOptimisticAgents.forEach { (optimisticId, confirmedId) ->
            val oldKey = agentQueueKey(hostId, optimisticId)
            val newKey = agentQueueKey(hostId, confirmedId)
            if (oldKey != newKey) {
                if (runningAgentKeys.remove(oldKey)) {
                    runningAgentKeys.add(newKey)
                }
                lastMarkedSeenByAgent.remove(oldKey)?.let { seenEntry ->
                    val curNew = lastMarkedSeenByAgent[newKey]
                    if (curNew == null || seenEntry.first > curNew.first) {
                        lastMarkedSeenByAgent[newKey] = seenEntry
                    }
                }
            }
            val oldDraftKey = "$hostId::$optimisticId"
            val newDraftKey = "$hostId::$confirmedId"
            if (oldDraftKey != newDraftKey) {
                val migratedDraft = composerDraftsByScope.remove(oldDraftKey)
                if (!migratedDraft.isNullOrEmpty() && !composerDraftsByScope.containsKey(newDraftKey)) {
                    composerDraftsByScope[newDraftKey] = migratedDraft
                }
            }
        }

        fun resolveNextSelection(prev: OrbitUiState): Pair<String?, Boolean> {
            val remappedAgentId = prev.selectedAgentId?.let { currentId ->
                detail.replacedOptimisticAgents[currentId] ?: currentId
            }
            val nextSelectedAgentId = when {
                deepLinkMatched -> deepLinkAgentId
                deepLinkAgentId != null && !deepLinkMissingToast -> deepLinkAgentId
                shouldForceLatest -> latestAgentByTime?.agentId
                prev.isNewSessionMode -> null
                remappedAgentId != null && (remappedAgentId.startsWith("opt_") || detail.agents.any { it.agentId == remappedAgentId }) -> remappedAgentId
                else -> latestAgentByTime?.agentId
            }
            val nextNewSessionMode = if (shouldForceLatest || deepLinkMatched) false else prev.isNewSessionMode
            return nextSelectedAgentId to nextNewSessionMode
        }

        // Perform all blocking JNI calls outside `_state.update` CAS loop
        val (preNextAgentId, _) = resolveNextSelection(preState)
        val preMatchedAgent = detail.agents.firstOrNull { it.agentId == preNextAgentId }
        val preNextCwd = preMatchedAgent?.cwd
            ?: preState.activeCwd.takeIf { it.isNotBlank() && it != "~" }
            ?: detail.workspaces.firstOrNull()?.cwd
            ?: detail.discoveredProjects.firstOrNull()?.path
            ?: "~"
        val prePreferredProvider = preMatchedAgent?.provider
            ?: preState.composer.provider.takeIf { detail.host.availableProviders.isEmpty() || it in detail.host.availableProviders }
            ?: detail.host.availableProviders.firstOrNull()
            ?: preState.composer.provider
        val savedSelection = draftSelectionsByProvider[prePreferredProvider]
        val (preDefaultDraftModel, preDefaultDraftEffort) = syncDefaultModelAndEffort(
            detail = detail,
            provider = prePreferredProvider,
            desiredModel = if (hasUserCustomizedDraftModel && preState.composer.provider == prePreferredProvider) {
                preState.composer.model
            } else {
                savedSelection?.first
            },
            desiredEffort = if (hasUserCustomizedDraftModel && preState.composer.provider == prePreferredProvider) {
                preState.composer.effort
            } else {
                savedSelection?.second
            },
        )
        val preResolvedForAgent = preMatchedAgent?.let { ag ->
            resolvedModelSelection(
                hostId = hostId,
                provider = ag.provider,
                desiredModel = ag.model ?: preDefaultDraftModel,
                desiredEffort = ag.effort,
            )
        }
        val shouldFetchFiles = preState.hostDetail?.host?.hostId != hostId ||
            preNextCwd != preState.activeCwd ||
            preState.workspaceFiles.isEmpty()
        val fetchedFiles = if (shouldFetchFiles) {
            runCatching { core?.workspaceFiles(hostId, preNextCwd) }.getOrNull()
        } else {
            null
        }

        var stateUpdated = false
        _state.update { prev ->
            stateUpdated = false
            if (prev.selectedHostId != hostId) return@update prev
            if (prev.hostDetail?.host?.hostId == hostId && detail.revision < prev.hostDetail.revision) {
                return@update prev
            }
            val (nextSelectedAgentId, nextNewSessionMode) = resolveNextSelection(prev)
            val matchedAgent = detail.agents.firstOrNull { it.agentId == nextSelectedAgentId }
            val nextCwd = matchedAgent?.cwd
                ?: prev.activeCwd.takeIf { it.isNotBlank() && it != "~" }
                ?: detail.workspaces.firstOrNull()?.cwd
                ?: detail.discoveredProjects.firstOrNull()?.path
                ?: "~"

            val preferredProvider = matchedAgent?.provider
                ?: prev.composer.provider.takeIf { detail.host.availableProviders.isEmpty() || it in detail.host.availableProviders }
                ?: detail.host.availableProviders.firstOrNull()
                ?: prev.composer.provider

            val catalog = pureCatalogFor(detail, preferredProvider)
            val fallbackDraftModel = if (preferredProvider == prePreferredProvider) {
                preDefaultDraftModel
            } else {
                catalog?.configuredDefaultModel
                    ?: catalog?.models?.firstOrNull { it.isDefault }?.id
                    ?: catalog?.models?.firstOrNull()?.id
            }
            val fallbackDraftEffort = if (preferredProvider == prePreferredProvider) {
                preDefaultDraftEffort
            } else {
                val spec = catalog?.models?.firstOrNull { it.id == fallbackDraftModel }
                    ?: catalog?.models?.firstOrNull { it.isDefault }
                    ?: catalog?.models?.firstOrNull()
                pureResolveEffortForSpec(spec, draftSelectionsByProvider[preferredProvider]?.second, catalog?.configuredDefaultEffort)
            }
            val samePreAgent = matchedAgent != null && matchedAgent.agentId == preMatchedAgent?.agentId && preferredProvider == prePreferredProvider
            val resolvedForAgent = if (samePreAgent) preResolvedForAgent else null
            val resolvedModel = resolvedForAgent?.selectedModelId ?: matchedAgent?.model ?: fallbackDraftModel
            val resolvedEffort = resolvedForAgent?.selectedEffort ?: run {
                val modelSpec = catalog?.models?.firstOrNull { it.id == resolvedModel }
                    ?: catalog?.models?.firstOrNull { it.isDefault }
                    ?: catalog?.models?.firstOrNull()
                matchedAgent?.let { ag ->
                    pureResolveEffortForSpec(
                        spec = modelSpec,
                        desired = ag.effort,
                        catalogDefault = catalog?.configuredDefaultEffort,
                    )
                } ?: fallbackDraftEffort
            }
            val resolvedMode = OrbitFormatters.normalizeSessionMode(matchedAgent?.mode ?: prev.composer.mode)
            val files = if (nextCwd == preNextCwd && fetchedFiles != null) fetchedFiles else prev.workspaceFiles

            var migratedQueues = prev.queuedPromptsByAgent
            detail.replacedOptimisticAgents.forEach { (optimisticId, confirmedId) ->
                val oldKey = agentQueueKey(hostId, optimisticId)
                val newKey = agentQueueKey(hostId, confirmedId)
                val pending = migratedQueues[oldKey]
                if (!pending.isNullOrEmpty() && oldKey != newKey) {
                    migratedQueues = (migratedQueues - oldKey) +
                        (newKey to (migratedQueues[newKey].orEmpty() + pending))
                }
            }

            val keepExistingStage = !nextNewSessionMode &&
                nextSelectedAgentId != null &&
                prev.agentStage?.hostId == hostId &&
                prev.agentStage.agent?.agentId == nextSelectedAgentId
            val nextAgentStage = if (keepExistingStage) prev.agentStage else null
            val nextOccupancy = if (!nextNewSessionMode &&
                nextSelectedAgentId != null &&
                prev.selectedHostId == hostId &&
                prev.contextOccupancy?.agentId == nextSelectedAgentId
            ) {
                prev.contextOccupancy
            } else {
                null
            }

            stateUpdated = true
            val prevCached = prev.hostDetailsByHostId[hostId]
            val nextDetailsByHost = if (prevCached == null || detail.revision >= prevCached.revision) {
                prev.hostDetailsByHostId + (hostId to detail)
            } else {
                prev.hostDetailsByHostId
            }
            prev.copy(
                hostDetail = detail,
                hostDetailsByHostId = nextDetailsByHost,
                selectedAgentId = nextSelectedAgentId,
                isNewSessionMode = nextNewSessionMode,
                agentStage = nextAgentStage,
                stageHasOlderTurns = if (keepExistingStage) prev.stageHasOlderTurns else false,
                stageOldestLoadedSeq = if (keepExistingStage) prev.stageOldestLoadedSeq else 0uL,
                stageWindowStartTurnIndex = if (keepExistingStage) prev.stageWindowStartTurnIndex else 0u,
                stageAuxRevision = if (keepExistingStage) prev.stageAuxRevision else 0uL,
                isLoadingOlderTurns = if (keepExistingStage) prev.isLoadingOlderTurns else false,
                contextOccupancy = nextOccupancy,
                activeCwd = nextCwd,
                workspaceFiles = files,
                queuedPromptsByAgent = migratedQueues,
                composer = prev.composer.copy(
                    provider = preferredProvider,
                    model = resolvedModel,
                    effort = resolvedEffort,
                    fastMode = matchedAgent?.fastMode ?: prev.composer.fastMode,
                    mode = resolvedMode,
                ),
            )
        }

        if (!stateUpdated) return

        val stateSnapshot = _state.value
        if (stateSnapshot.selectedHostId != hostId) return
        val activeAgentId = stateSnapshot.selectedAgentId
        if (!stateSnapshot.isNewSessionMode && activeAgentId != null) {
            detail.agents.firstOrNull { it.agentId == activeAgentId }?.let { activeCard ->
                markAgentSeenThrottled(
                    hostId = hostId,
                    agentId = activeAgentId,
                    seq = activeCard.latestSeq,
                    immediate = !activeCard.isForegroundRunning(),
                    force = cardNeedsSeenSync(activeCard),
                )
            }
        }

        if (deepLinkMissingToast) {
            postToast("Session not found")
        }

        autoOpenedLatestAgentId?.let { latestId ->
            runCatching { core?.openAgentTimeline(hostId, latestId) }
        }

        dispatchAgentNotificationsAndQueues(
            hostId = hostId,
            agents = detail.agents,
            activeAgentId = activeAgentId,
        )
        observeContextOccupancySignals()
        refreshSidebarInternal()
        if (activeAgentId != null && !stateSnapshot.isNewSessionMode) {
            reloadStageInternal(hostId, activeAgentId)
        }
    }

    private fun reloadHostDetailIfSelected(hostId: String) {
        if (_state.value.selectedHostId == hostId) {
            reloadHostDetailInternal(hostId)
        } else {
            refreshCachedHostDetailInternal(hostId)
        }
    }

    private fun refreshCachedHostDetailInternal(hostId: String): FfiHostDetail? {
        val clean = hostId.trim()
        if (clean.isEmpty()) return null
        val detail = runCatching { core?.hostDetail(clean) }.getOrNull() ?: return null
        _state.update { prev ->
            if (prev.hosts.isNotEmpty() && prev.hosts.none { it.hostId == clean } && prev.selectedHostId != clean) {
                return@update prev
            }
            val existing = prev.hostDetailsByHostId[clean]
            if (existing != null && detail.revision < existing.revision) {
                return@update prev
            }
            val updatedMap = prev.hostDetailsByHostId + (clean to detail)
            if (prev.selectedHostId == clean && (prev.hostDetail == null || detail.revision >= prev.hostDetail.revision)) {
                prev.copy(hostDetail = detail, hostDetailsByHostId = updatedMap)
            } else {
                prev.copy(hostDetailsByHostId = updatedMap)
            }
        }
        return detail
    }

    fun ensureHostDetailCached(hostId: String, forceRefresh: Boolean = false) {
        val clean = hostId.trim()
        if (clean.isEmpty()) return
        if (!forceRefresh && _state.value.detailForHost(clean) != null) return
        viewModelScope.launch(Dispatchers.IO) {
            if (_state.value.selectedHostId == clean) {
                reloadHostDetailInternal(clean)
            } else {
                refreshCachedHostDetailInternal(clean)
            }
        }
    }

    fun refreshAllHostsCachedDetails() {
        val hostIds = _state.value.hosts.map { it.hostId }
        if (hostIds.isEmpty()) return
        viewModelScope.launch(Dispatchers.IO) {
            hostIds.forEach { hid ->
                if (_state.value.selectedHostId == hid) {
                    reloadHostDetailInternal(hid)
                } else {
                    refreshCachedHostDetailInternal(hid)
                }
            }
        }
    }

    suspend fun refreshAllHostsForArchived() {
        withContext(Dispatchers.IO) {
            val hostIds = _state.value.hosts.map { it.hostId }
            hostIds.forEach { hid ->
                if (_state.value.selectedHostId == hid) {
                    reloadHostDetailInternal(hid)
                } else {
                    refreshCachedHostDetailInternal(hid)
                }
            }
            refreshSidebarInternal()
        }
    }

    private fun checkHostNotifications(hostId: String) {
        val detail = refreshCachedHostDetailInternal(hostId) ?: return
        dispatchAgentNotificationsAndQueues(
            hostId = hostId,
            agents = detail.agents,
            activeAgentId = null,
        )
    }

    private fun compactHostLabelForNotification(hostId: String): String? {
        val snap = _state.value
        if (snap.hosts.size <= 1) return null
        val card = snap.detailForHost(hostId)?.host
            ?: snap.hosts.firstOrNull { it.hostId == hostId }
            ?: return null
        return formatCompactHostLabel(card.displayName, card.hostname).takeIf { it.isNotBlank() }
    }

    private fun dispatchAgentNotificationsAndQueues(
        hostId: String,
        agents: List<FfiAgentCard>,
        activeAgentId: String?,
    ) {
        val hostLabel = compactHostLabelForNotification(hostId)
        agents.forEach { ag ->
            val qKey = agentQueueKey(hostId, ag.agentId)
            val busy = ag.isForegroundRunning() || ag.isAwaitingPermission
            if (ag.isAwaitingPermission) {
                val shouldNotify = !isAppInForeground || ag.agentId != activeAgentId
                if (shouldNotify && notifiedApprovalAgentKeys.add(qKey)) {
                    OrbitNotificationHelper.notifyApprovalRequired(
                        context = getApplication(),
                        hostId = hostId,
                        agentId = ag.agentId,
                        title = ag.title.ifBlank { OrbitFormatters.providerLabel(ag.provider) },
                        body = "Approval needed in ${OrbitFormatters.shortPath(ag.cwd)}",
                        hostLabel = hostLabel,
                    )
                }
            } else if (notifiedApprovalAgentKeys.remove(qKey)) {
                OrbitNotificationHelper.cancelApprovalNotification(
                    context = getApplication(),
                    hostId = hostId,
                    agentId = ag.agentId,
                )
            }
            val holdingSettle = ag.isBackgroundWaiting() || ag.isSessionInFlight()
            if (busy) {
                runningAgentKeys.add(qKey)
            } else if (ag.attentionLabel == "error" && runningAgentKeys.remove(qKey)) {
                if (!isAppInForeground) {
                    notifyAgentSettledInBackground(hostId, ag)
                }
            } else if (!holdingSettle && runningAgentKeys.remove(qKey)) {
                if (!isAppInForeground) {
                    notifyAgentSettledInBackground(hostId, ag)
                }
                if (ag.agentId != activeAgentId &&
                    _state.value.queuedPromptsByAgent[qKey]?.isNotEmpty() == true
                ) {
                    drainNextQueuedPromptIfSettled(hostId, ag.agentId)
                }
            }
        }
    }

    private fun notifyAgentSettledInBackground(hostId: String, ag: FfiAgentCard) {
        val title = ag.title.ifBlank { OrbitFormatters.providerLabel(ag.provider) }
        val hostLabel = compactHostLabelForNotification(hostId)
        if (ag.attentionLabel == "error") {
            OrbitNotificationHelper.notifyAgentError(
                context = getApplication(),
                hostId = hostId,
                agentId = ag.agentId,
                title = title,
                body = ag.statusLabel.ifBlank { "Agent run ended with an error." },
                hostLabel = hostLabel,
            )
        } else {
            OrbitNotificationHelper.notifyAgentCompleted(
                context = getApplication(),
                hostId = hostId,
                agentId = ag.agentId,
                title = title,
                body = ag.taskSummary?.takeIf { it.isNotBlank() } ?: "Run completed.",
                hostLabel = hostLabel,
            )
        }
    }

    internal fun markAwaitingRemoteOlderPrepend(hostId: String, agentId: String) {
        awaitingRemoteOlderPrependAtMs[agentQueueKey(hostId, agentId)] = SystemClock.elapsedRealtime()
    }

    internal fun clearAwaitingRemoteOlderPrepend(hostId: String, agentId: String) {
        awaitingRemoteOlderPrependAtMs.remove(agentQueueKey(hostId, agentId))
    }

    /**
     * Resolves a fast loopback HTTP/1.1 Range URL (`http://127.0.0.1:<port>/m/...`) for
     * zero-Base64 image/video/audio/PDF streaming backed by Rust's bounded disk cache.
     */
    fun resolveMediaUrl(hostId: String, cwd: String, path: String): FfiMediaUrl? {
        val cleanHost = hostId.trim()
        val cleanPath = path.trim()
        if (cleanHost.isEmpty() || cleanPath.isEmpty()) return null
        val cleanCwd = cwd.trim().ifEmpty { "~" }
        return runCatching {
            core?.resolveMediaUrl(cleanHost, cleanCwd, cleanPath)
        }.getOrNull()
    }

    /**
     * Resolves a loopback HTTP media URL off the UI thread (`Dispatchers.IO`) and delivers the
     * URL back on `Dispatchers.Main.immediate` so Compose tap handlers never block on JNA.
     */
    fun resolveMediaUrlAsync(
        hostId: String,
        cwd: String,
        path: String,
        onResult: (String?) -> Unit,
    ) {
        viewModelScope.launch(Dispatchers.IO) {
            val url = resolveMediaUrl(hostId, cwd, path)?.url
            withContext(Dispatchers.Main.immediate) {
                onResult(url)
            }
        }
    }

    /**
     * Commits an incremental head-prepend outcome directly into `OrbitAndroidStore._state` so
     * subsequent `TimelineChanged` reloads see the updated revision & turns without triggering
     * a redundant full `reset = true` re-fetch (`H-10`).
     */
    internal fun commitStagePrependOutcome(
        hostId: String,
        agentId: String,
        outcome: StagePrependOutcome,
        windowStartTurnIndex: UInt? = null,
    ) {
        _state.update { prev ->
            if (prev.selectedHostId != hostId || prev.selectedAgentId != agentId || prev.isNewSessionMode) {
                return@update prev
            }
            if (prev.agentStage?.hostId == hostId &&
                prev.agentStage.agent?.agentId == agentId &&
                prev.agentStage.revision > outcome.stage.revision
            ) {
                return@update prev
            }
            prev.copy(
                agentStage = outcome.stage,
                stageHasOlderTurns = outcome.hasOlderHistory || outcome.hasOlderTurns,
                stageOldestLoadedSeq = outcome.oldestLoadedSeq,
                stageWindowStartTurnIndex = windowStartTurnIndex ?: prev.stageWindowStartTurnIndex,
                stageAuxRevision = outcome.auxRevision,
                isLoadingOlderTurns = false,
            )
        }
    }

    private fun isAwaitingRemoteOlderPrepend(hostId: String, agentId: String): Boolean {
        val key = agentQueueKey(hostId, agentId)
        val ts = awaitingRemoteOlderPrependAtMs[key] ?: return false
        if (SystemClock.elapsedRealtime() - ts > 10_000L) {
            awaitingRemoteOlderPrependAtMs.remove(key)
            return false
        }
        return true
    }

    private fun reloadStageInternal(hostId: String, agentId: String) {
        val prevState = _state.value
        if (prevState.selectedHostId != hostId || prevState.selectedAgentId != agentId || prevState.isNewSessionMode) {
            return
        }
        val prevStage = prevState.agentStage
        val sameStage = prevStage != null &&
            prevStage.hostId == hostId &&
            (prevStage.agent?.agentId ?: prevState.selectedAgentId) == agentId
        val sinceRev = if (sameStage) prevStage!!.revision else 0uL
        val sinceAuxRev = if (sameStage && prevState.stageAuxRevision > 0uL) prevState.stageAuxRevision else null

        // When a remote older-history page arrives via `TimelineChanged`, prefer incremental
        // `agentStagePrependDelta(omitSessionDiffs = true)` so unchanged suffix turns & diffs are preserved (`H-10`).
        var appliedPrepend: StagePrependOutcome? = null
        if (sameStage && isAwaitingRemoteOlderPrepend(hostId, agentId)) {
            val prevTurns = prevStage.turns
            val prependReq = FfiAgentStagePrependRequest(
                hostId = hostId,
                agentId = agentId,
                sinceRevision = sinceRev,
                sinceAuxRevision = sinceAuxRev,
                knownFirstTurnKey = prevTurns.firstOrNull()?.key.orEmpty(),
                knownSecondTurnKey = prevTurns.getOrNull(1)?.key.orEmpty(),
                knownTailTurnKey = prevTurns.lastOrNull()?.key.orEmpty(),
                knownTurnCount = prevTurns.size.toUInt(),
                knownLatestSeq = prevStage.latestSeq.takeIf { it > 0uL },
                omitSessionDiffs = true,
            )
            val prependDelta = runCatching {
                core?.agentStagePrependDelta(prependReq)
            }.getOrNull()
            if (prependDelta != null && !prependDelta.fallbackFull) {
                val candidate = StageDeltaReducer.applyStagePrependDelta(prevStage, hostId, agentId, prependDelta)
                if (candidate != null && candidate.madeHeadProgress) {
                    appliedPrepend = candidate
                    clearAwaitingRemoteOlderPrepend(hostId, agentId)
                }
            }
        }

        val stage: FfiAgentStage
        val effectiveHasOlder: Boolean
        val nextOldestLoadedSeq: ULong
        val nextWindowStartTurnIndex: UInt
        val nextAuxRevision: ULong
        if (appliedPrepend != null) {
            stage = appliedPrepend.stage
            effectiveHasOlder = appliedPrepend.hasOlderHistory || appliedPrepend.hasOlderTurns
            nextOldestLoadedSeq = appliedPrepend.oldestLoadedSeq
            nextWindowStartTurnIndex = 0u
            nextAuxRevision = appliedPrepend.auxRevision
        } else {
            val activeTurnLimit = if (sameStage) {
                maxOf(24u, prevStage.turns.size.toUInt())
            } else {
                24u
            }
            val sinceWindowStart = if (sameStage && sinceRev > 0uL) {
                prevState.stageWindowStartTurnIndex
            } else {
                null
            }
            var delta = runCatching {
                core?.agentStageDeltaRequest(
                    FfiAgentStageDeltaRequest(
                        hostId = hostId,
                        agentId = agentId,
                        sinceRevision = sinceRev,
                        sinceAuxRevision = sinceAuxRev,
                        turnLimit = activeTurnLimit,
                        sinceWindowStartTurnIndex = sinceWindowStart,
                    ),
                )
            }.getOrNull() ?: return
            if (!delta.reset && sinceRev > 0uL && prevStage != null && delta.replaceFromTurnIndex.toInt() > prevStage.turns.size) {
                delta = runCatching {
                    core?.agentStageDeltaRequest(
                        FfiAgentStageDeltaRequest(
                            hostId = hostId,
                            agentId = agentId,
                            sinceRevision = 0uL,
                            sinceAuxRevision = null,
                            turnLimit = activeTurnLimit,
                            sinceWindowStartTurnIndex = null,
                        ),
                    )
                }.getOrNull() ?: delta
            }
            val merged = StageDeltaReducer.merge(prevStage, hostId, agentId, delta)
            stage = merged.stage
            effectiveHasOlder = merged.hasOlderHistory || merged.windowStartTurnIndex > 0u
            nextOldestLoadedSeq = merged.oldestLoadedSeq
            nextWindowStartTurnIndex = merged.windowStartTurnIndex
            nextAuxRevision = merged.auxRevision
            if (sameStage &&
                (nextOldestLoadedSeq != prevState.stageOldestLoadedSeq ||
                    stage.turns.firstOrNull()?.key != prevStage.turns.firstOrNull()?.key)
            ) {
                clearAwaitingRemoteOlderPrepend(hostId, agentId)
            }
        }

        val midState = _state.value
        if (midState.selectedHostId != hostId || midState.selectedAgentId != agentId || midState.isNewSessionMode) {
            return
        }
        if (midState.agentStage?.hostId == hostId && midState.agentStage.agent?.agentId == agentId &&
            midState.agentStage.revision > stage.revision
        ) {
            return
        }

        val resolvedForStageAgent = stage.agent?.let { ag ->
            resolvedModelSelection(
                hostId = hostId,
                provider = ag.provider,
                desiredModel = ag.model,
                desiredEffort = ag.effort,
            )
        }

        var stageApplied = false
        _state.update { prev ->
            stageApplied = false
            if (prev.selectedHostId != hostId || prev.selectedAgentId != agentId || prev.isNewSessionMode) return@update prev
            if (prev.agentStage?.hostId == hostId && prev.agentStage.agent?.agentId == agentId &&
                prev.agentStage.revision > stage.revision
            ) {
                return@update prev
            }
            val ag = stage.agent
            val nextComposer = if (ag != null) {
                prev.composer.copy(
                    provider = ag.provider,
                    model = resolvedForStageAgent?.selectedModelId ?: ag.model,
                    effort = resolvedForStageAgent?.selectedEffort ?: ag.effort,
                    fastMode = ag.fastMode,
                    mode = OrbitFormatters.normalizeSessionMode(ag.mode),
                )
            } else {
                prev.composer
            }
            val headUnchanged = nextOldestLoadedSeq == prev.stageOldestLoadedSeq &&
                stage.turns.firstOrNull()?.key == prev.agentStage?.turns?.firstOrNull()?.key
            stageApplied = true
            prev.copy(
                agentStage = stage,
                stageHasOlderTurns = effectiveHasOlder,
                stageOldestLoadedSeq = nextOldestLoadedSeq,
                stageWindowStartTurnIndex = nextWindowStartTurnIndex,
                stageAuxRevision = nextAuxRevision,
                isLoadingOlderTurns = prev.isLoadingOlderTurns && effectiveHasOlder && headUnchanged && appliedPrepend == null,
                activeCwd = ag?.cwd ?: prev.activeCwd,
                composer = nextComposer,
            )
        }

        if (!stageApplied) return

        // Pure scroll-up history prepends never alter sidebar unread/status state: skip redundant sidebar rebuilds.
        if (appliedPrepend != null) return

        val curAfter = _state.value
        if (!curAfter.isNewSessionMode && curAfter.selectedHostId == hostId && curAfter.selectedAgentId == agentId) {
            val seenSeq = maxOf(stage.agent?.latestSeq ?: 0uL, stage.latestSeq)
            val settled = stage.agent?.isForegroundRunning() != true
            markAgentSeenThrottled(
                hostId = hostId,
                agentId = agentId,
                seq = seenSeq,
                immediate = settled,
                force = cardNeedsSeenSync(stage.agent),
            )
            if (settled) {
                refreshSidebarInternal()
            }
        }
        observeContextOccupancySignals()

        val queueKey = agentQueueKey(hostId, agentId)
        val ag = stage.agent
        val isBusy = (ag?.isForegroundRunning() == true) ||
            (ag?.isAwaitingPermission == true)
        val holdingSettle = (ag?.isBackgroundWaiting() == true) ||
            (ag?.isSessionInFlight() == true)
        if (isBusy) {
            runningAgentKeys.add(queueKey)
        } else if (ag?.attentionLabel == "error" && runningAgentKeys.remove(queueKey)) {
            if (!isAppInForeground) {
                notifyAgentSettledInBackground(hostId, ag)
            }
        } else if (!holdingSettle && runningAgentKeys.remove(queueKey)) {
            if (!isAppInForeground && ag != null) {
                notifyAgentSettledInBackground(hostId, ag)
            }
            if (_state.value.queuedPromptsByAgent[queueKey]?.isNotEmpty() == true) {
                drainNextQueuedPromptIfSettled(hostId, agentId)
            }
        }
    }

    fun selectHost(hostId: String) {
        pendingDeepLink = null
        val navGen = navigationGeneration.incrementAndGet()
        modelSelectionGeneration.incrementAndGet()
        val usageGen = usageInsightsGeneration.incrementAndGet()
        resetContextOccupancyTracking(clearObservedScope = true)
        val prevSnapshot = _state.value
        val prevScope = composerScopeKey(prevSnapshot.selectedHostId, prevSnapshot.selectedAgentId, prevSnapshot.isNewSessionMode)
        saveComposerTextForScope(prevScope, prevSnapshot.composer.text)
        val nextScope = composerScopeKey(hostId, null, false)
        val restoredText = nextScope?.let { composerDraftsByScope[it] }.orEmpty()
        prefs.edit().putString(KEY_LAST_HOST_ID, hostId).apply()
        _state.update { prev ->
            val (nextComposer, nextExtrasMap) = transitionScopedComposerInState(
                prev = prev,
                nextScope = nextScope,
                restoredText = restoredText,
            )
            prev.copy(
                selectedHostId = hostId,
                hostSelectionEpoch = prev.nextHostSelectionEpoch(hostId),
                selectedAgentId = null,
                isNewSessionMode = false,
                agentStage = null,
                contextOccupancy = null,
                usageInsights = null,
                gitReview = null,
                hostDetail = prev.detailForHost(hostId),
                workspaceFiles = emptyList(),
                pushDevicesSnapshot = null,
                activeCwd = "~",
                terminalScreen = null,
                composer = nextComposer,
                composerExtrasByScope = nextExtrasMap,
                lastError = null,
            )
        }
        viewModelScope.launch(Dispatchers.IO) {
            connectHostIfDisconnected(core, hostId)
            if (navigationGeneration.get() != navGen || _state.value.selectedHostId != hostId) return@launch
            reloadHostDetailInternal(hostId)
            if (navigationGeneration.get() != navGen || _state.value.selectedHostId != hostId) return@launch
            runCatching { core?.refreshProviderModels(hostId, false) }
            runCatching { core?.refreshQuotas(hostId) }
            refreshUsageInsightsInternal(hostId, _state.value.usageInsightsDays, usageGen)
            if (navigationGeneration.get() != navGen || _state.value.selectedHostId != hostId) return@launch
            val cwd = _state.value.activeCwd
            runCatching { core?.fetchGitStatus(hostId, cwd) }
            runCatching { core?.fetchGitDiff(hostId, cwd, null, _state.value.gitStagedMode) }
            runCatching { core?.fetchWorkspaceFiles(hostId, cwd) }
        }
    }

    private fun resolveHostConnectionState(hostId: String): FfiConnectionState? {
        val snapshot = _state.value
        snapshot.hosts.firstOrNull { it.hostId == hostId }?.let { return it.connectionState }
        snapshot.hostDetail?.takeIf { it.host.hostId == hostId }?.let { return it.host.connectionState }
        return null
    }

    private fun connectHostIfDisconnected(targetCore: OrbitMobileCore?, hostId: String): Boolean {
        val state = resolveHostConnectionState(hostId)
        if (!HostRefreshPolicy.shouldConnectOnRefresh(state)) {
            return false
        }
        runCatching { targetCore?.connectHost(hostId) }
        return true
    }

    fun refreshSelectedHost() {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val usageGen = usageInsightsGeneration.incrementAndGet()
        val days = cur.usageInsightsDays
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.refreshHost(hostId) }
            runCatching { core?.refreshProviderModels(hostId, true) }
            runCatching { core?.refreshQuotas(hostId) }
            refreshUsageInsightsInternal(hostId, days, usageGen)
            reloadHostDetailIfSelected(hostId)
            if (_state.value.selectedHostId != hostId) return@launch
            val cwd = _state.value.activeCwd
            runCatching { core?.fetchGitStatus(hostId, cwd) }
            runCatching { core?.fetchGitDiff(hostId, cwd, null, _state.value.gitStagedMode) }
            runCatching { core?.fetchWorkspaceFiles(hostId, cwd) }
            invalidateContextOccupancy(hostId = hostId, clearCached = false)
        }
    }

    fun reconnectHost(hostId: String) {
        val name = _state.value.hosts.firstOrNull { it.hostId == hostId }?.displayName ?: "host"
        postToast("Reconnecting to $name…")
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.connectHost(hostId) }
            runCatching { core?.refreshHost(hostId) }
            runCatching { core?.refreshProviderModels(hostId, false) }
            runCatching { core?.refreshQuotas(hostId) }
            reloadFleetInternal()
            if (_state.value.selectedHostId == hostId) {
                reloadHostDetailInternal(hostId)
            }
        }
    }

    fun reconnectSelectedHost() {
        val hostId = _state.value.selectedHostId ?: return
        reconnectHost(hostId)
    }

    fun refreshStageAndHost() {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: run {
            reloadFleet()
            return
        }
        if (cur.isRefreshingStage) return
        _state.update { it.copy(isRefreshingStage = true) }
        viewModelScope.launch(Dispatchers.IO) {
            val startedAt = SystemClock.elapsedRealtime()
            try {
                reloadFleetInternal()
                val hostState = resolveHostConnectionState(hostId)
                if (HostRefreshPolicy.shouldConnectOnRefresh(hostState)) {
                    runCatching { core?.connectHost(hostId) }
                } else if (HostRefreshPolicy.isOnline(hostState)) {
                    runCatching { core?.refreshHost(hostId) }
                    val latest = _state.value
                    val agentId = latest.selectedAgentId?.takeIf { !latest.isNewSessionMode }
                    if (agentId != null) {
                        runCatching { core?.openAgentTimeline(hostId, agentId) }
                    }
                    val cwd = _state.value.activeCwd
                    val staged = _state.value.gitStagedMode
                    runCatching { core?.fetchGitStatus(hostId, cwd) }
                    runCatching { core?.fetchGitDiff(hostId, cwd, null, staged) }
                    runCatching { core?.fetchWorkspaceFiles(hostId, cwd) }
                }
                val elapsed = SystemClock.elapsedRealtime() - startedAt
                if (elapsed < 350L) {
                    delay(350L - elapsed)
                }
                reloadFleetInternal()
                reloadHostDetailInternal(hostId)
                val settled = _state.value
                val settledAgentId = settled.selectedAgentId?.takeIf { !settled.isNewSessionMode }
                if (settledAgentId != null && settled.selectedHostId == hostId) {
                    reloadStageInternal(hostId, settledAgentId)
                }
                val cwd = _state.value.activeCwd
                val review = runCatching { core?.gitReview(hostId, cwd, null) }.getOrNull()
                val files = runCatching { core?.workspaceFiles(hostId, cwd) }.getOrNull()
                _state.update { prev ->
                    prev.copy(
                        gitReview = review ?: prev.gitReview,
                        workspaceFiles = files ?: prev.workspaceFiles,
                    )
                }
            } finally {
                _state.update { it.copy(isRefreshingStage = false) }
            }
        }
    }

    fun discoverLocalDaemon() {
        viewModelScope.launch(Dispatchers.IO) {
            val uri = runCatching { core?.discoverLocalDaemonUri() }.getOrNull()
            if (uri != null) {
                _state.update { it.copy(localDaemonUri = uri) }
                pairHost(uri)
            } else {
                postToast("No local daemon discovered on this device")
            }
        }
    }

    fun pairHost(uri: String, onSuccess: (() -> Unit)? = null) {
        val trimmed = uri.trim()
        if (trimmed.isEmpty()) return
        if (trimmed.startsWith("orbit://sync-login", ignoreCase = true)) {
            importCloudSyncDeviceLinkUri(trimmed, onSuccess)
            return
        }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val readyCore = core ?: coreReady.await()
                if (readyCore == null) {
                    _state.update { it.copy(lastError = "Orbit core is not ready yet") }
                    return@launch
                }
                val card = readyCore.pairHost(trimmed)
                _state.update { it.copy(lastError = null) }
                reloadFleetInternal()
                selectHost(card.hostId)
                OrbitFirebaseMessagingBridge.loadPersistedToken(getApplication())?.let { token ->
                    registerPushToken(OrbitFirebaseMessagingBridge.PLATFORM_ANDROID_FCM, token)
                }
                postToast("Paired ${card.displayName}")
                onSuccess?.let { viewModelScope.launch(Dispatchers.Main) { it() } }
            } catch (t: Throwable) {
                _state.update { it.copy(lastError = extractErrorMessage(t, "Failed to pair host")) }
            }
        }
    }

    fun removeHost(hostId: String) {
        viewModelScope.launch(Dispatchers.IO) {
            try {
                core?.removeHost(hostId)
                val hostPrefix = "$hostId::"
                runningAgentKeys.removeIf { it.startsWith(hostPrefix) }
                notifiedApprovalAgentKeys.removeIf { it.startsWith(hostPrefix) }
                OrbitNotificationHelper.cancelHostNotifications(getApplication(), hostId)
                drainingAgentKeys.removeIf { it.startsWith(hostPrefix) }
                remoteSyncedComposerScopesByHost.remove(hostId)
                composerDraftsByScope.keys.toList().forEach { k ->
                    if (k.startsWith(hostPrefix)) composerDraftsByScope.remove(k)
                }
                _state.update { prev ->
                    val cleanedHosts = prev.hosts.filterNot { it.hostId == hostId }
                    val cleanedQueues = prev.queuedPromptsByAgent.filterKeys { !it.startsWith(hostPrefix) }
                    val cleanedDetails = prev.hostDetailsByHostId - hostId
                    val cleanedScheduleRuns = prev.scheduleRunsById.filterKeys { !it.startsWith(hostPrefix) }
                    val cleanedExtras = prev.composerExtrasByScope.filterKeys { !it.startsWith(hostPrefix) }
                    if (prev.selectedHostId == hostId) {
                        prev.copy(
                            hosts = cleanedHosts,
                            selectedHostId = null,
                            hostSelectionEpoch = prev.nextHostSelectionEpoch(null),
                            hostDetail = null,
                            hostDetailsByHostId = cleanedDetails,
                            scheduleRunsById = cleanedScheduleRuns,
                            composerExtrasByScope = cleanedExtras,
                            selectedAgentId = null,
                            agentStage = null,
                            contextOccupancy = null,
                            usageInsights = null,
                            gitReview = null,
                            isDiffInspectorOpen = false,
                            terminalScreen = null,
                            queuedPromptsByAgent = cleanedQueues,
                        )
                    } else {
                        prev.copy(
                            hosts = cleanedHosts,
                            hostDetailsByHostId = cleanedDetails,
                            scheduleRunsById = cleanedScheduleRuns,
                            composerExtrasByScope = cleanedExtras,
                            queuedPromptsByAgent = cleanedQueues,
                        )
                    }
                }
                observeContextOccupancySignals()
                reloadFleetInternal()
                _state.value.selectedHostId?.let { reloadHostDetailInternal(it) }
            } catch (t: Throwable) {
                _state.update { it.copy(lastError = extractErrorMessage(t, "Failed to remove host")) }
            }
        }
    }

    fun updateHostConfiguration(
        hostId: String,
        customName: String?,
        routeMode: FfiHostRouteMode?,
        sshAlias: String?,
        remoteDaemonPort: UShort?,
        customDirectEndpoint: String?,
        relayUrl: String?,
        reconnect: Boolean = true,
    ) {
        viewModelScope.launch(Dispatchers.IO) {
            try {
                core?.updateHostConfig(
                    hostId = hostId,
                    customName = customName?.trim()?.ifEmpty { null },
                    routeMode = routeMode,
                    sshAlias = sshAlias?.trim()?.ifEmpty { null },
                    remoteDaemonPort = remoteDaemonPort,
                    customDirectEndpoint = customDirectEndpoint?.trim()?.ifEmpty { null },
                    relayUrl = relayUrl?.trim()?.ifEmpty { null },
                    reconnect = reconnect,
                )
                reloadFleetInternal()
                if (hostId == _state.value.selectedHostId) {
                    reloadHostDetailInternal(hostId)
                }
                postToast("Host configuration updated")
            } catch (t: Throwable) {
                _state.update { it.copy(lastError = extractErrorMessage(t, "Failed to update host settings")) }
            }
        }
    }

    fun startNewSession(cwd: String? = null, hostId: String? = null) {
        startNewSessionInWorkspace(cwd = cwd, provider = null, hostId = hostId)
    }

    fun startNewSessionInWorkspace(
        cwd: String? = null,
        provider: FfiProviderKind? = null,
        hostId: String? = null,
    ) {
        pendingDeepLink = null
        val prevSnapshot = _state.value
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: prevSnapshot.selectedHostId
        val switchingHost = targetHostId != null && targetHostId != prevSnapshot.selectedHostId
        val nextCwd = cwd?.trim()?.takeIf { it.isNotBlank() }
            ?: if (switchingHost) "~" else prevSnapshot.activeCwd
        prefs.edit().putString(KEY_LAST_CWD, nextCwd).apply()
        if (switchingHost) {
            prefs.edit().putString(KEY_LAST_HOST_ID, targetHostId).apply()
        }
        val targetProvider = provider ?: prevSnapshot.composer.provider
        val saved = draftSelectionsByProvider[targetProvider]
        val desiredModel = if (hasUserCustomizedDraftModel && prevSnapshot.composer.provider == targetProvider) {
            prevSnapshot.composer.model
        } else {
            saved?.first
        }
        val desiredEffort = if (hasUserCustomizedDraftModel && prevSnapshot.composer.provider == targetProvider) {
            prevSnapshot.composer.effort
        } else {
            saved?.second
        }
        val prevScope = composerScopeKey(prevSnapshot.selectedHostId, prevSnapshot.selectedAgentId, prevSnapshot.isNewSessionMode)
        saveComposerTextForScope(prevScope, prevSnapshot.composer.text)
        val nextDraftScope = composerScopeKey(targetHostId, null, true)
        val restoredDraftText = nextDraftScope?.let { composerDraftsByScope[it] }.orEmpty()
        val navGen = navigationGeneration.incrementAndGet()
        val selectionGen = modelSelectionGeneration.incrementAndGet()
        val usageGen = if (switchingHost) usageInsightsGeneration.incrementAndGet() else usageInsightsGeneration.get()
        val defaultPermissionMode = loadSavedDefaultPermissionMode(getApplication())
        resetContextOccupancyTracking(clearObservedScope = true)
        _state.update { prev ->
            val (nextComposer, nextExtrasMap) = transitionScopedComposerInState(
                prev = prev,
                nextScope = nextDraftScope,
                restoredText = restoredDraftText,
                provider = targetProvider,
                model = desiredModel,
                effort = desiredEffort,
                mode = defaultPermissionMode,
            )
            val cachedTargetDetail = if (switchingHost) prev.detailForHost(targetHostId) else prev.hostDetail
            prev.copy(
                selectedHostId = targetHostId,
                hostSelectionEpoch = prev.nextHostSelectionEpoch(targetHostId),
                hostDetail = cachedTargetDetail,
                selectedAgentId = null,
                isNewSessionMode = true,
                showGlobalOverview = false,
                agentStage = null,
                contextOccupancy = null,
                usageInsights = if (switchingHost) null else prev.usageInsights,
                gitReview = if (switchingHost) null else prev.gitReview,
                terminalScreen = if (switchingHost) null else prev.terminalScreen,
                pushDevicesSnapshot = if (switchingHost) null else prev.pushDevicesSnapshot,
                workspaceFiles = if (switchingHost) emptyList() else prev.workspaceFiles,
                stageHasOlderTurns = false,
                stageOldestLoadedSeq = 0uL,
                stageWindowStartTurnIndex = 0u,
                stageAuxRevision = 0uL,
                activeCwd = nextCwd,
                composer = nextComposer,
                composerExtrasByScope = nextExtrasMap,
                lastError = null,
            )
        }
        viewModelScope.launch(Dispatchers.IO) {
            if (switchingHost) {
                connectHostIfDisconnected(core, targetHostId)
                if (navigationGeneration.get() != navGen || _state.value.selectedHostId != targetHostId) return@launch
                reloadHostDetailInternal(targetHostId)
                if (navigationGeneration.get() != navGen || _state.value.selectedHostId != targetHostId) return@launch
                runCatching { core?.refreshProviderModels(targetHostId, false) }
                runCatching { core?.refreshQuotas(targetHostId) }
                refreshUsageInsightsInternal(targetHostId, _state.value.usageInsightsDays, usageGen)
            }
            if (navigationGeneration.get() != navGen) return@launch
            val detailForModel = _state.value.detailForHost(targetHostId)
            val (resolvedModel, resolvedEffort) = syncDefaultModelAndEffort(
                detail = detailForModel,
                provider = targetProvider,
                desiredModel = desiredModel,
                desiredEffort = desiredEffort,
            )
            if (modelSelectionGeneration.get() == selectionGen && navigationGeneration.get() == navGen) {
                draftSelectionsByProvider[targetProvider] = resolvedModel to resolvedEffort
                _state.update { prev ->
                    if (prev.selectedHostId != targetHostId || !prev.isNewSessionMode || prev.composer.provider != targetProvider) {
                        prev
                    } else {
                        prev.copy(
                            composer = prev.composer.copy(
                                model = resolvedModel,
                                effort = resolvedEffort,
                            )
                        )
                    }
                }
            }
            if (targetHostId == null || navigationGeneration.get() != navGen) return@launch
            val checkBeforeHydrate = _state.value
            if (checkBeforeHydrate.selectedHostId != targetHostId || !checkBeforeHydrate.isNewSessionMode) return@launch
            hydrateRemoteSyncedComposerDraft(targetHostId, null, true)
            runCatching { core?.fetchWorkspaceFiles(targetHostId, nextCwd) }
            runCatching { core?.fetchGitStatus(targetHostId, nextCwd) }
            runCatching { core?.fetchGitDiff(targetHostId, nextCwd, null, _state.value.gitStagedMode) }
            if (navigationGeneration.get() != navGen) return@launch
            val files = runCatching { core?.workspaceFiles(targetHostId, nextCwd) }.getOrNull().orEmpty()
            val review = runCatching { core?.gitReview(targetHostId, nextCwd, null) }.getOrNull()
            _state.update { prev ->
                if (prev.selectedHostId != targetHostId || !prev.isNewSessionMode || !OrbitFormatters.pathsEquivalent(prev.activeCwd, nextCwd)) {
                    prev
                } else {
                    prev.copy(workspaceFiles = files, gitReview = review)
                }
            }
            refreshSidebarInternal()
        }
    }

    fun inspectGitDiffAtCwd(cwd: String, hostId: String? = null) {
        val cleanCwd = cwd.trim().ifEmpty { "~" }
        val prevSnapshot = _state.value
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: prevSnapshot.selectedHostId ?: return
        val switchingHost = targetHostId != prevSnapshot.selectedHostId
        prefs.edit().putString(KEY_LAST_CWD, cleanCwd).apply()
        val prevScope = composerScopeKey(prevSnapshot.selectedHostId, prevSnapshot.selectedAgentId, prevSnapshot.isNewSessionMode)
        val nextDraftScope = composerScopeKey(targetHostId, null, true)
        val restoredDraftText = nextDraftScope?.let { composerDraftsByScope[it] }.orEmpty()
        if (switchingHost) {
            prefs.edit().putString(KEY_LAST_HOST_ID, targetHostId).apply()
            saveComposerTextForScope(prevScope, prevSnapshot.composer.text)
            navigationGeneration.incrementAndGet()
            modelSelectionGeneration.incrementAndGet()
            resetContextOccupancyTracking(clearObservedScope = true)
        }
        val navGen = navigationGeneration.get()
        _state.update { prev ->
            val (nextComposer, nextExtrasMap) = if (switchingHost) {
                transitionScopedComposerInState(prev, nextDraftScope, restoredDraftText)
            } else {
                prev.composer to prev.composerExtrasByScope
            }
            prev.copy(
                selectedHostId = targetHostId,
                hostSelectionEpoch = prev.nextHostSelectionEpoch(targetHostId),
                hostDetail = if (switchingHost) prev.detailForHost(targetHostId) else prev.hostDetail,
                selectedAgentId = if (switchingHost) null else prev.selectedAgentId,
                isNewSessionMode = if (switchingHost) true else prev.isNewSessionMode,
                agentStage = if (switchingHost) null else prev.agentStage,
                contextOccupancy = if (switchingHost) null else prev.contextOccupancy,
                composer = nextComposer,
                composerExtrasByScope = nextExtrasMap,
                showGlobalOverview = false,
                activeCwd = cleanCwd,
                isDiffInspectorOpen = true,
                gitSelectedPath = null,
                gitReview = if (switchingHost) null else prev.gitReview,
            )
        }
        if (switchingHost) {
            viewModelScope.launch(Dispatchers.IO) {
                connectHostIfDisconnected(core, targetHostId)
                if (navigationGeneration.get() != navGen || _state.value.selectedHostId != targetHostId) return@launch
                reloadHostDetailInternal(targetHostId)
                if (navigationGeneration.get() != navGen || _state.value.selectedHostId != targetHostId) return@launch
                loadGitReview(cwd = cleanCwd, path = null)
                refreshSidebarInternal()
            }
        } else {
            loadGitReview(cwd = cleanCwd, path = null)
        }
    }

    fun openTerminalAtCwd(cwd: String, hostId: String? = null) {
        val cleanCwd = cwd.trim().ifEmpty { "~" }
        val prevSnapshot = _state.value
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: prevSnapshot.selectedHostId ?: return
        val switchingHost = targetHostId != prevSnapshot.selectedHostId
        prefs.edit().putString(KEY_LAST_CWD, cleanCwd).apply()
        val prevScope = composerScopeKey(prevSnapshot.selectedHostId, prevSnapshot.selectedAgentId, prevSnapshot.isNewSessionMode)
        val nextDraftScope = composerScopeKey(targetHostId, null, true)
        val restoredDraftText = nextDraftScope?.let { composerDraftsByScope[it] }.orEmpty()
        if (switchingHost) {
            prefs.edit().putString(KEY_LAST_HOST_ID, targetHostId).apply()
            saveComposerTextForScope(prevScope, prevSnapshot.composer.text)
            navigationGeneration.incrementAndGet()
            modelSelectionGeneration.incrementAndGet()
            resetContextOccupancyTracking(clearObservedScope = true)
        }
        val navGen = navigationGeneration.get()
        _state.update { prev ->
            val (nextComposer, nextExtrasMap) = if (switchingHost) {
                transitionScopedComposerInState(prev, nextDraftScope, restoredDraftText)
            } else {
                prev.composer to prev.composerExtrasByScope
            }
            prev.copy(
                selectedHostId = targetHostId,
                hostSelectionEpoch = prev.nextHostSelectionEpoch(targetHostId),
                hostDetail = if (switchingHost) prev.detailForHost(targetHostId) else prev.hostDetail,
                selectedAgentId = if (switchingHost) null else prev.selectedAgentId,
                isNewSessionMode = if (switchingHost) true else prev.isNewSessionMode,
                agentStage = if (switchingHost) null else prev.agentStage,
                contextOccupancy = if (switchingHost) null else prev.contextOccupancy,
                terminalScreen = if (switchingHost) null else prev.terminalScreen,
                composer = nextComposer,
                composerExtrasByScope = nextExtrasMap,
                showGlobalOverview = false,
                activeCwd = cleanCwd,
            )
        }
        val cur = _state.value
        viewModelScope.launch(Dispatchers.IO) {
            if (switchingHost) {
                connectHostIfDisconnected(core, targetHostId)
                if (navigationGeneration.get() != navGen || _state.value.selectedHostId != targetHostId) return@launch
            }
            val detail = runCatching { core?.hostDetail(targetHostId) }.getOrNull()
            val matching = detail?.terminals?.firstOrNull { term ->
                OrbitFormatters.pathsEquivalent(term.cwd, cleanCwd)
            }
            if (matching != null) {
                runCatching { core?.attachTerminal(targetHostId, matching.terminalId, 1u) }
            } else {
                runCatching { core?.startTerminal(targetHostId, cleanCwd, cur.terminalCols, cur.terminalRows) }
            }
            reloadHostDetailInternal(targetHostId)
            val scr = runCatching { core?.terminalScreen(targetHostId) }.getOrNull()
            _state.update { if (it.selectedHostId == targetHostId) it.copy(terminalScreen = scr) else it }
            if (switchingHost) {
                refreshSidebarInternal()
            }
        }
    }

    fun selectAgent(agentId: String) {
        pendingDeepLink = null
        val prevSnapshot = _state.value
        val hostId = prevSnapshot.selectedHostId ?: return
        val navGen = navigationGeneration.incrementAndGet()
        modelSelectionGeneration.incrementAndGet()
        if (prevSnapshot.selectedAgentId != agentId || prevSnapshot.isNewSessionMode) {
            resetContextOccupancyTracking(clearObservedScope = true)
        }
        OrbitNotificationHelper.cancelAgentNotifications(getApplication(), hostId, agentId)
        val prevScope = composerScopeKey(prevSnapshot.selectedHostId, prevSnapshot.selectedAgentId, prevSnapshot.isNewSessionMode)
        saveComposerTextForScope(prevScope, prevSnapshot.composer.text)
        val nextScope = composerScopeKey(hostId, agentId, false)
        val restoredText = nextScope?.let { composerDraftsByScope[it] }.orEmpty()
        _state.update { prev ->
            val keepStage = prev.agentStage?.hostId == hostId && prev.agentStage.agent?.agentId == agentId
            val keepOccupancy = !prev.isNewSessionMode && prev.selectedHostId == hostId && prev.contextOccupancy?.agentId == agentId
            val (nextComposer, nextExtrasMap) = transitionScopedComposerInState(prev, nextScope, restoredText)
            prev.copy(
                selectedAgentId = agentId,
                isNewSessionMode = false,
                showGlobalOverview = false,
                composer = nextComposer,
                composerExtrasByScope = nextExtrasMap,
                agentStage = if (keepStage) prev.agentStage else null,
                contextOccupancy = if (keepOccupancy) prev.contextOccupancy else null,
                isLoadingOlderTurns = false,
                stageHasOlderTurns = if (keepStage) prev.stageHasOlderTurns else false,
                stageOldestLoadedSeq = if (keepStage) prev.stageOldestLoadedSeq else 0uL,
                stageWindowStartTurnIndex = if (keepStage) prev.stageWindowStartTurnIndex else 0u,
                stageAuxRevision = if (keepStage) prev.stageAuxRevision else 0uL,
                lastError = null,
            )
        }
        viewModelScope.launch(Dispatchers.IO) {
            if (navigationGeneration.get() != navGen) return@launch
            val curBeforeHydrate = _state.value
            if (curBeforeHydrate.selectedHostId != hostId || curBeforeHydrate.isNewSessionMode || curBeforeHydrate.selectedAgentId != agentId) {
                return@launch
            }
            hydrateRemoteSyncedComposerDraft(hostId, agentId, false)
            val matchedSeq = _state.value.hostDetail?.agents?.firstOrNull { it.agentId == agentId }?.latestSeq ?: 0uL
            markAgentSeenThrottled(hostId, agentId, matchedSeq, immediate = true, force = true)
            runCatching { core?.openAgentTimeline(hostId, agentId) }
            if (navigationGeneration.get() != navGen) return@launch
            reloadStageInternal(hostId, agentId)
            if (navigationGeneration.get() != navGen) return@launch
            val curForGit = _state.value
            if (curForGit.selectedHostId != hostId || curForGit.isNewSessionMode || curForGit.selectedAgentId != agentId) {
                return@launch
            }
            val cwd = curForGit.activeCwd
            runCatching { core?.fetchWorkspaceFiles(hostId, cwd) }
            runCatching { core?.fetchGitStatus(hostId, cwd) }
            runCatching { core?.fetchGitDiff(hostId, cwd, null, curForGit.gitStagedMode) }
            if (navigationGeneration.get() != navGen) return@launch
            val files = runCatching { core?.workspaceFiles(hostId, cwd) }.getOrNull().orEmpty()
            val review = runCatching { core?.gitReview(hostId, cwd, null) }.getOrNull()
            _state.update { prev ->
                if (prev.selectedHostId != hostId || prev.isNewSessionMode || prev.selectedAgentId != agentId) {
                    prev
                } else {
                    prev.copy(workspaceFiles = files, gitReview = review)
                }
            }
            refreshSidebarInternal()
        }
    }

    fun archiveAgent(agentId: String, hostId: String? = null) {
        val resolvedHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        val qKey = agentQueueKey(resolvedHostId, agentId)
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.archiveAgent(resolvedHostId, agentId) }
            runningAgentKeys.remove(qKey)
            notifiedApprovalAgentKeys.remove(qKey)
            drainingAgentKeys.remove(qKey)
            OrbitNotificationHelper.cancelAgentNotifications(getApplication(), resolvedHostId, agentId)
            val cur = _state.value
            if (cur.selectedHostId == resolvedHostId && cur.selectedAgentId == agentId) {
                val defaultMode = loadSavedDefaultPermissionMode(getApplication())
                var clearedActive = false
                _state.update {
                    if (it.selectedHostId == resolvedHostId && it.selectedAgentId == agentId) {
                        clearedActive = true
                        it.copy(
                            selectedAgentId = null,
                            isNewSessionMode = true,
                            agentStage = null,
                            contextOccupancy = null,
                            composer = it.composer.copy(mode = defaultMode),
                        )
                    } else {
                        clearedActive = false
                        it
                    }
                }
                if (clearedActive) {
                    resetContextOccupancyTracking(clearObservedScope = true)
                }
            }
            reloadHostDetailIfSelected(resolvedHostId)
            refreshSidebarInternal()
        }
    }

    fun detachAgent(agentId: String, hostId: String? = null, successMessage: String? = null) {
        val resolvedHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.detachAgent(resolvedHostId, agentId)
            }
                .onSuccess {
                    reloadHostDetailIfSelected(resolvedHostId)
                    refreshSidebarInternal()
                    if (!successMessage.isNullOrBlank()) {
                        postToast(successMessage)
                    }
                }
                .onFailure {
                    postToast(extractErrorMessage(it, "Failed to detach subagent"))
                }
        }
    }

    fun archiveAgentsForHosts(targets: List<Pair<String, String>>) {
        val unique = targets
            .mapNotNull { (h, a) ->
                val ch = h.trim()
                val ca = a.trim()
                if (ch.isEmpty() || ca.isEmpty()) null else ch to ca
            }
            .distinct()
        if (unique.isEmpty()) return
        viewModelScope.launch(Dispatchers.IO) {
            val activeCore = core ?: coreReady.await() ?: return@launch
            var archivedCount = 0
            val affectedHosts = LinkedHashSet<String>()
            for ((hostId, agentId) in unique) {
                try {
                    activeCore.archiveAgent(hostId, agentId)
                    archivedCount += 1
                    affectedHosts.add(hostId)
                } catch (ce: CancellationException) {
                    throw ce
                } catch (_: Throwable) {
                    // Continue archiving remaining completed sessions.
                }
            }
            val cur = _state.value
            val selectedArchived = unique.any { (h, a) ->
                h == cur.selectedHostId && a == cur.selectedAgentId
            }
            if (selectedArchived) {
                val defaultMode = loadSavedDefaultPermissionMode(getApplication())
                resetContextOccupancyTracking(clearObservedScope = true)
                _state.update {
                    it.copy(
                        selectedAgentId = null,
                        isNewSessionMode = true,
                        agentStage = null,
                        contextOccupancy = null,
                        composer = it.composer.copy(mode = defaultMode),
                    )
                }
            }
            reloadFleetInternal()
            affectedHosts.forEach { reloadHostDetailInternal(it) }
            refreshSidebarInternal()
            if (archivedCount > 0) {
                postToast(
                    if (archivedCount == 1) "Archived 1 session" else "Archived $archivedCount sessions",
                )
            }
        }
    }

    fun selectWorkspaceCwd(cwd: String, hostId: String? = null) {
        val clean = cwd.trim().ifEmpty { "~" }
        prefs.edit().putString(KEY_LAST_CWD, clean).apply()
        startNewSession(cwd = clean, hostId = hostId)
    }

    fun browseDirectory(path: String? = null, hostId: String? = null) {
        val cur = _state.value
        val resolvedHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: cur.selectedHostId ?: return
        val target = path ?: if (resolvedHostId == cur.selectedHostId) cur.activeCwd.takeIf { it != "~" } else null
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.listDirectory(resolvedHostId, target) }
            refreshCachedHostDetailInternal(resolvedHostId)
        }
    }

    fun pinProject(name: String, directory: String, hostId: String? = null) {
        val resolvedHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        val cleanName = name.trim().ifEmpty { OrbitFormatters.shortPath(directory) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                core?.upsertProject(null, resolvedHostId, cleanName, listOf(directory))
                reloadFleetInternal()
                postToast("Pinned $cleanName")
            } catch (t: Throwable) {
                _state.update { it.copy(lastError = extractErrorMessage(t, "Failed to pin project")) }
            }
        }
    }

    fun removeProject(projectId: String) {
        viewModelScope.launch(Dispatchers.IO) {
            try {
                core?.removeProject(projectId)
                reloadFleetInternal()
            } catch (t: Throwable) {
                _state.update { it.copy(lastError = extractErrorMessage(t, "Failed to remove project")) }
            }
        }
    }

    fun refreshWorkspaceFiles() {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.fetchWorkspaceFiles(hostId, cur.activeCwd) }
            val files = runCatching { core?.workspaceFiles(hostId, cur.activeCwd) }.getOrNull().orEmpty()
            _state.update { if (it.selectedHostId == hostId && it.activeCwd == cur.activeCwd) it.copy(workspaceFiles = files) else it }
        }
    }

    // --- Composer & Agent Config ---

    fun updateComposerText(text: String) {
        val cur = _state.value
        if (cur.composer.text == text) return
        val scope = composerScopeKey(cur.selectedHostId, cur.selectedAgentId, cur.isNewSessionMode)
        if (scope != null) {
            if (text.isEmpty()) composerDraftsByScope.remove(scope)
            else composerDraftsByScope[scope] = text
        }
        val nextComposer = cur.composer.copy(text = text)
        _state.update { it.copy(composer = it.composer.copy(text = text)) }
        publishLiveComposerDraft(
            hostId = cur.selectedHostId,
            agentId = cur.selectedAgentId,
            isNewSession = cur.isNewSessionMode,
            text = text,
            composer = nextComposer,
            immediate = text.isEmpty(),
        )
    }

    private fun resolvedModelSelection(
        hostId: String?,
        provider: FfiProviderKind,
        desiredModel: String?,
        desiredEffort: FfiReasoningEffort?,
    ): FfiResolvedModelSelection? = runCatching {
        core?.resolveModelSelection(
            FfiModelSelectionRequest(
                hostId = hostId,
                provider = provider,
                desiredModel = desiredModel,
                desiredEffort = desiredEffort,
            )
        )
    }.getOrNull()

    private fun syncDefaultModelAndEffort(
        detail: FfiHostDetail?,
        provider: FfiProviderKind,
        desiredModel: String? = null,
        desiredEffort: FfiReasoningEffort? = null,
    ): Pair<String?, FfiReasoningEffort?> {
        resolvedModelSelection(
            hostId = detail?.host?.hostId ?: _state.value.selectedHostId,
            provider = provider,
            desiredModel = desiredModel,
            desiredEffort = desiredEffort,
        )?.let { resolved ->
            return resolved.selectedModelId to resolved.selectedEffort
        }
        val catalog = OrbitFormatters.catalogFor(detail, provider)
        val resolvedModel = desiredModel?.takeIf { id ->
            catalog.models.isEmpty() || catalog.models.any { it.id == id }
        }
            ?: catalog.configuredDefaultModel
            ?: catalog.models.firstOrNull { it.isDefault }?.id
            ?: catalog.models.firstOrNull()?.id
        val spec = catalog.models.firstOrNull { it.id == resolvedModel }
            ?: catalog.models.firstOrNull { it.isDefault }
            ?: catalog.models.firstOrNull()
        val resolvedEffort = OrbitFormatters.resolveEffort(
            spec = spec,
            desired = desiredEffort,
            catalogDefault = catalog.configuredDefaultEffort,
        )
        return resolvedModel to resolvedEffort
    }

    private val modelSelectionGeneration = AtomicLong(0L)

    fun switchDraftProvider(provider: FfiProviderKind) {
        val prev = _state.value
        draftSelectionsByProvider[prev.composer.provider] =
            prev.composer.model to prev.composer.effort
        hasUserCustomizedDraftModel = true
        val saved = draftSelectionsByProvider[provider]
        selectProviderModelAndEffort(provider, saved?.first, saved?.second)
    }

    fun selectEffort(effort: FfiReasoningEffort) {
        val cur = _state.value
        selectProviderModelAndEffort(cur.composer.provider, cur.composer.model, effort)
    }

    fun selectProviderModelAndEffort(
        provider: FfiProviderKind,
        model: String?,
        effort: FfiReasoningEffort?,
    ) {
        val prev = _state.value
        val gen = modelSelectionGeneration.incrementAndGet()
        val isDraft = prev.isNewSessionMode || prev.selectedAgentId == null
        if (isDraft) {
            hasUserCustomizedDraftModel = true
            draftSelectionsByProvider[provider] = model to effort
        }

        _state.update {
            it.copy(
                composer = it.composer.copy(
                    provider = provider,
                    model = model,
                    effort = effort,
                )
            )
        }

        val hostId = prev.selectedHostId
        val agentId = prev.selectedAgentId
        val activeProvider = prev.activeAgent?.provider
        val detailSnapshot = prev.hostDetail

        viewModelScope.launch(Dispatchers.IO) {
            val (resolvedModel, resolvedEffort) = syncDefaultModelAndEffort(
                detail = detailSnapshot,
                provider = provider,
                desiredModel = model,
                desiredEffort = effort,
            )
            if (modelSelectionGeneration.get() != gen) return@launch
            if (isDraft) {
                draftSelectionsByProvider[provider] = resolvedModel to resolvedEffort
            }
            var scopeStillActive = false
            var publishedComposer: ComposerDraftState? = null
            _state.update { cur ->
                scopeStillActive = cur.selectedHostId == hostId &&
                    cur.isNewSessionMode == prev.isNewSessionMode &&
                    (if (isDraft) cur.selectedAgentId == null else cur.selectedAgentId == agentId)
                if (!scopeStillActive) {
                    cur
                } else {
                    val nextComposer = cur.composer.copy(
                        provider = provider,
                        model = resolvedModel,
                        effort = resolvedEffort,
                    )
                    publishedComposer = nextComposer
                    cur.copy(composer = nextComposer)
                }
            }
            if (!scopeStillActive || modelSelectionGeneration.get() != gen) return@launch
            if (hostId == null || agentId == null || isDraft) {
                val composerSnap = publishedComposer ?: _state.value.composer
                publishLiveComposerDraft(
                    hostId = hostId,
                    agentId = null,
                    isNewSession = true,
                    text = composerSnap.text,
                    composer = composerSnap,
                    immediate = true,
                )
                return@launch
            }
            if (activeProvider != null && activeProvider != provider) {
                runCatching { core?.switchAgentProvider(hostId, agentId, provider, resolvedModel, resolvedEffort, null) }
            } else {
                runCatching { core?.setAgentConfig(hostId, agentId, resolvedModel, resolvedEffort) }
            }
            reloadHostDetailIfSelected(hostId)
            invalidateContextOccupancy(hostId = hostId, agentId = agentId, clearCached = true)
        }
    }

    fun toggleFastMode() {
        setFastMode(!_state.value.composer.fastMode)
    }

    fun setFastMode(enabled: Boolean) {
        val prev = _state.value
        _state.update {
            it.copy(
                composer = it.composer.copy(fastMode = enabled),
                toastMessage = if (enabled) "Fast mode enabled" else "Fast mode disabled",
            )
        }
        val hostId = prev.selectedHostId ?: return
        val agentId = prev.selectedAgentId
        if (prev.isNewSessionMode || agentId == null) {
            val updated = _state.value
            publishLiveComposerDraft(
                hostId = hostId,
                agentId = null,
                isNewSession = true,
                text = updated.composer.text,
                composer = updated.composer,
                immediate = true,
            )
            return
        }
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.setAgentFastMode(hostId, agentId, enabled) }
            reloadStageInternal(hostId, agentId)
        }
    }

    /**
     * Persists the account-wide Default Permission Mode from Settings -> General (`R2-P1-2`, `H-55`),
     * works even when unpaired, updates `composer.mode` ONLY when composing a new session
     * (`isNewSessionMode || selectedAgentId == null`), and NEVER mutates an open active session.
     */
    fun setAccountDefaultPermissionMode(mode: FfiSessionMode) {
        val normalized = OrbitFormatters.normalizeSessionMode(mode)
        val updatedAtMs = saveDefaultPermissionMode(getApplication(), normalized)
        _state.update { prev ->
            if (prev.isNewSessionMode || prev.selectedAgentId == null) {
                prev.copy(composer = prev.composer.copy(mode = normalized))
            } else {
                prev
            }
        }
        val modeSlug = when (normalized) {
            FfiSessionMode.Auto -> "auto"
            FfiSessionMode.AcceptEdits -> "accept_edits"
            FfiSessionMode.FullAccess -> "full_access"
            else -> "default"
        }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = core ?: coreReady.await()
                activeCore?.setAccountDefaultMode(normalized, updatedAtMs)
                activeCore?.updateUiPreferences(
                    FfiClientUiPreferencesPatch(defaultSessionMode = modeSlug),
                )
            } catch (ce: CancellationException) {
                throw ce
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to save default mode"))
            }
        }
    }

    fun selectSessionMode(mode: FfiSessionMode) {
        val normalized = OrbitFormatters.normalizeSessionMode(mode)
        val prev = _state.value
        _state.update { it.copy(composer = it.composer.copy(mode = normalized)) }
        if (prev.isNewSessionMode || prev.selectedAgentId == null) {
            val updated = _state.value
            val updatedAtMs = saveDefaultPermissionMode(getApplication(), normalized)
            val modeSlug = when (normalized) {
                FfiSessionMode.Auto -> "auto"
                FfiSessionMode.AcceptEdits -> "accept_edits"
                FfiSessionMode.FullAccess -> "full_access"
                else -> "default"
            }
            viewModelScope.launch(Dispatchers.IO) {
                runCatching { core?.setAccountDefaultMode(normalized, updatedAtMs) }
                runCatching {
                    core?.updateUiPreferences(
                        FfiClientUiPreferencesPatch(defaultSessionMode = modeSlug),
                    )
                }
            }
            publishLiveComposerDraft(
                hostId = updated.selectedHostId,
                agentId = null,
                isNewSession = true,
                text = updated.composer.text,
                composer = updated.composer,
                immediate = true,
            )
            return
        }
        val hostId = prev.selectedHostId ?: return
        val agentId = prev.selectedAgentId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.setSessionMode(hostId, agentId, normalized) }
            reloadStageInternal(hostId, agentId)
        }
    }

    fun attachImageBytes(filename: String, mimeType: String?, bytes: ByteArray) {
        stageAttachmentBytes(
            filename = filename,
            mimeType = mimeType ?: "image/png",
            bytes = bytes,
            isImage = true,
        )
    }

    fun attachFileBytes(filename: String, mimeType: String?, bytes: ByteArray) {
        stageAttachmentBytes(
            filename = filename,
            mimeType = mimeType,
            bytes = bytes,
            isImage = false,
        )
    }

    private fun stageAttachmentBytes(
        filename: String,
        mimeType: String?,
        bytes: ByteArray,
        isImage: Boolean,
    ) {
        val originSnapshot = _state.value
        val hostId = originSnapshot.selectedHostId ?: run {
            postToast("Select a host first to attach files")
            return
        }
        val originScope = composerScopeKey(
            originSnapshot.selectedHostId,
            originSnapshot.selectedAgentId,
            originSnapshot.isNewSessionMode,
        )
        val safeName = filename.trim().ifEmpty { if (isImage) "image.png" else "attachment.bin" }
        _state.update { it.copy(composer = it.composer.copy(isStagingAttachment = true)) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val staged = core?.stageAttachment(hostId, safeName, mimeType, bytes)
                    ?: throw IllegalStateException("Core is not ready")
                val item = StagedAttachmentItem(
                    path = staged.path,
                    filename = staged.filename.ifBlank { safeName },
                    sizeBytes = staged.sizeBytes.toLong(),
                    isImage = isImage,
                    previewBytes = if (isImage) bytes else null,
                )
                _state.update { prev ->
                    applyStagedAttachmentCompletionAtomic(
                        prev = prev,
                        originHostId = hostId,
                        originScope = originScope,
                        item = item,
                    )
                }
            } catch (t: Throwable) {
                _state.update { prev ->
                    applyStagedAttachmentCompletionAtomic(
                        prev = prev,
                        originHostId = hostId,
                        originScope = originScope,
                        item = null,
                    )
                }
                postToast(extractErrorMessage(t, "Failed to stage attachment"))
            }
        }
    }

    fun removeStagedAttachment(id: String) {
        _state.update { prev ->
            prev.copy(
                composer = prev.composer.copy(
                    stagedAttachments = prev.composer.stagedAttachments.filterNot { it.id == id }
                )
            )
        }
    }

    fun registerInlineMention(
        token: String,
        kind: String,
        path: String? = null,
        staged: Boolean = false,
        label: String = "",
    ) {
        if (token.isBlank()) return
        val reg = InlineMentionRegistration(
            token = token,
            kind = kind,
            path = path,
            staged = staged,
            label = label,
        )
        _state.update { prev ->
            val filtered = prev.composer.inlineMentions.filterNot { it.token == token }
            prev.copy(
                composer = prev.composer.copy(inlineMentions = filtered + reg)
            )
        }
        if (kind == "terminal") {
            val cur = _state.value
            val hostId = cur.selectedHostId ?: return
            viewModelScope.launch(Dispatchers.IO) {
                val scr = runCatching { core?.terminalScreen(hostId) }.getOrNull()
                if (scr != null) {
                    _state.update { it.copy(terminalScreen = scr) }
                }
            }
        }
    }

    suspend fun filterSlashCommands(query: String): List<FfiSlashCommand> {
        val cur = _state.value
        val q = query.trim()
        val isDraft = cur.isNewSessionMode || cur.selectedAgentId == null
        val detail = cur.hostDetail
        val supportsV2 = detail?.host?.supportsCommandKernelV2 == true
        val managedSkills = detail?.managedSkills.orEmpty()
        val activeAgentId = cur.selectedAgentId?.takeIf { !isDraft }
        val hasActiveGoal = activeAgentId != null && detail?.goalRuns.orEmpty().any {
            it.agentId == activeAgentId &&
                (it.status == FfiGoalStatus.RUNNING || it.status == FfiGoalStatus.PAUSED || it.status == FfiGoalStatus.VERIFYING)
        }
        val activeLoopCount = if (activeAgentId != null) {
            detail?.schedules.orEmpty().count {
                it.kind == FfiScheduleKind.HEARTBEAT &&
                    it.targetAgentId == activeAgentId &&
                    (it.status == FfiScheduleStatus.ACTIVE || it.status == FfiScheduleStatus.PAUSED)
            }.toUInt()
        } else {
            0u
        }
        return withContext(Dispatchers.IO) {
            runCatching {
                core?.querySlashCommands(
                    FfiCommandCatalogQuery(
                        hostId = cur.selectedHostId,
                        cwd = cur.activeCwd.takeIf { it.isNotBlank() },
                        agentId = activeAgentId,
                        acpAgentId = cur.activeAgent?.acpAgentId,
                        query = q,
                        platform = FfiClientPlatform.ANDROID,
                        isDraftSession = isDraft,
                        provider = cur.activeAgent?.provider ?: cur.composer.provider,
                        model = cur.activeAgent?.model ?: cur.composer.model,
                        activeMode = cur.activeAgent?.mode ?: cur.composer.mode,
                        fastModeEnabled = cur.activeAgent?.fastMode ?: cur.composer.fastMode,
                        hasActiveGoal = hasActiveGoal,
                        activeLoopCount = activeLoopCount,
                        supportsCommandKernelV2 = supportsV2,
                        managedSkills = managedSkills,
                    )
                )?.filter { d -> !isDraft || d.availableInDraft }
                    ?.map { d ->
                        FfiSlashCommand(
                            id = d.id,
                            command = d.command,
                            label = d.label,
                            description = d.description,
                            shortcutKey = d.shortcutKey,
                            iconKey = d.iconKey,
                            keywords = d.keywords + d.aliases,
                            desktopOnly = false,
                        )
                    }
            }.getOrNull()?.takeIf { it.isNotEmpty() || q.isNotEmpty() }
                ?: runCatching { core?.slashCommands(FfiClientPlatform.ANDROID, q.ifEmpty { null }) }.getOrNull()
                ?: cur.slashCommands
        }
    }

    suspend fun rankMentionCandidates(query: String, limit: UInt = 11u): List<FfiMentionCandidate> {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return emptyList()
        val cwd = cur.activeCwd
        val workspaceId = cur.activeWorkspaceId
        val activeAgentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode }
        return withContext(Dispatchers.IO) {
            runCatching {
                core?.rankMentionCandidates(
                    FfiMentionRankRequest(
                        hostId = hostId,
                        cwd = cwd,
                        query = query,
                        limit = limit,
                        workspaceId = workspaceId,
                        activeAgentId = activeAgentId,
                    )
                )
            }.getOrNull().orEmpty()
        }
    }

    fun executeSlashCommand(
        cmd: FfiSlashCommand,
        onOpenTerminal: () -> Unit = {},
        onOpenSettings: () -> Unit = {},
        onOpenSideQuestion: () -> Unit = {},
        onOpenAutomations: () -> Unit = {},
        onOpenWorkspaceBoard: () -> Unit = {},
        onOpenArchived: () -> Unit = {},
        onOpenFork: () -> Unit = {},
        onExportTranscript: () -> Unit = {},
    ) {
        when (cmd.id) {
            "plan" -> setSlashCommand("/plan")
            "goal" -> setSlashCommand("/goal")
            "review" -> setSlashCommand("/review")
            "diff" -> toggleDiffInspector()
            "compact" -> submitSlashCompact("")
            "btw" -> onOpenSideQuestion()
            "fast" -> toggleFastMode()
            "fork" -> onOpenFork()
            "automations" -> onOpenAutomations()
            "board" -> onOpenWorkspaceBoard()
            "archived" -> onOpenArchived()
            "export" -> onExportTranscript()
            "supervised", "ask" -> {
                selectSessionMode(FfiSessionMode.Default)
                postToast("Permissions: Always Ask")
            }
            "auto" -> {
                if (cmd.command.equals("/edits", ignoreCase = true)) {
                    selectSessionMode(FfiSessionMode.AcceptEdits)
                    postToast("Permissions: Accept Edits")
                } else {
                    selectSessionMode(FfiSessionMode.Auto)
                    postToast("Permissions: Auto (Guardian)")
                }
            }
            "edits" -> {
                selectSessionMode(FfiSessionMode.AcceptEdits)
                postToast("Permissions: Accept Edits")
            }
            "full" -> {
                selectSessionMode(FfiSessionMode.FullAccess)
                postToast("Permissions: Full Access")
            }
            "terminal" -> onOpenTerminal()
            "new", "clear" -> {
                _state.update {
                    it.copy(composer = it.composer.copy(text = "", activeSlashCommand = null))
                }
                startNewSession()
            }
            "schedule", "arena" -> onOpenAutomations()
            "settings", "skills", "mcp", "doctor", "learn", "context" -> onOpenSettings()
            "copy" -> {
                val replyText = _state.value.agentStage?.turns
                    ?.asReversed()
                    ?.firstNotNullOfOrNull { turn ->
                        val term = (turn.terminalReply as? FfiTimelineItem.AssistantMessage)?.text?.trim()
                        val last = (turn.lastAssistantReply as? FfiTimelineItem.AssistantMessage)?.text?.trim()
                        term?.takeIf { it.isNotEmpty() } ?: last?.takeIf { it.isNotEmpty() }
                    }
                if (!replyText.isNullOrEmpty()) {
                    copyTextToClipboard(replyText, "Copied last reply")
                } else {
                    postToast("No assistant reply available to copy")
                }
            }
            "orbit", "orbit-handoff", "orbit-committee", "orbit-advisor" -> setSlashCommand("/${cmd.id}")
            else -> {
                val prefix = if (cmd.command.startsWith("/")) cmd.command else "/${cmd.command}"
                _state.update { prev ->
                    val rest = prev.composer.text.trim()
                    val nextText = if (rest.isEmpty()) "$prefix " else "$prefix $rest"
                    prev.copy(composer = prev.composer.copy(text = nextText))
                }
            }
        }
    }

    fun submitSlashCompact(extraFocus: String = "", followUpPrompt: String? = null) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val agentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode } ?: run {
            postToast("Start an active session first to compact context")
            return
        }
        val focusOpt = extraFocus.trim().takeIf { it.isNotEmpty() }
        val followOpt = followUpPrompt?.trim()?.takeIf { it.isNotEmpty() }
        val supportsV2 = cur.hostDetail?.host?.supportsCommandKernelV2 == true
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = core ?: throw IllegalStateException("Orbit core is not ready")
                if (!cur.isActiveAgentRunning && cur.activeAgent?.isAwaitingPermission != true &&
                    (supportsV2 || (focusOpt == null && followOpt == null))
                ) {
                    activeCore.compactAgentContextWithOptions(
                        hostId = hostId,
                        agentId = agentId,
                        focus = focusOpt,
                        followUpPrompt = followOpt,
                    )
                    invalidateContextOccupancy(hostId = hostId, agentId = agentId, clearCached = true)
                    reloadStageInternal(hostId, agentId)
                    postToast("Compacting conversation context…")
                    return@launch
                }
                val composed = composePromptViaCore(
                    hostId = hostId,
                    activeCwd = cur.activeCwd,
                    provider = cur.activeAgent?.provider ?: cur.composer.provider,
                    gitReview = cur.gitReview,
                    gitStagedMode = cur.gitStagedMode,
                    terminalScreen = cur.terminalScreen,
                    text = extraFocus.trim(),
                    mentionedFiles = emptyList(),
                    stagedAttachments = emptyList(),
                    inlineMentions = emptyList(),
                    includeGitDiff = false,
                    includeStagedDiff = false,
                    includeTerminal = false,
                    activeSlashCommand = "/compact",
                    quotedSnippets = emptyList(),
                ) ?: return@launch
                val qKey = agentQueueKey(hostId, agentId)
                runningAgentKeys.add(qKey)
                try {
                    activeCore.sendPromptWithMeta(
                        hostId = hostId,
                        agentId = agentId,
                        prompt = composed.wirePrompt,
                        displayPrompt = composed.displayPrompt,
                        badges = composed.badges,
                    )
                    if (followOpt != null && cur.selectedHost?.supportsServerQueue == true) {
                        activeCore.enqueuePrompt(
                            hostId = hostId,
                            agentId = agentId,
                            prompt = followOpt,
                            displayPrompt = followOpt,
                            badges = emptyList(),
                            queueId = null,
                        )
                    }
                } catch (sendErr: Throwable) {
                    runningAgentKeys.remove(qKey)
                    throw sendErr
                }
                invalidateContextOccupancy(hostId = hostId, agentId = agentId, clearCached = true)
                reloadStageInternal(hostId, agentId)
            } catch (t: Throwable) {
                _state.update { it.copy(lastError = extractErrorMessage(t, "Failed to compact context")) }
            }
        }
    }

    fun applyQuickWorkflow(slash: String) {
        when (slash.trim().lowercase()) {
            "/compact" -> submitSlashCompact("")
            "/plan" -> setSlashCommand("/plan")
            "/review" -> setSlashCommand("/review")
            else -> setSlashCommand(slash)
        }
    }

    private fun buildComposerContextAndQuoteInputs(
        hostId: String,
        gitReview: FfiGitReview?,
        gitStagedMode: Boolean,
        terminalScreen: FfiTerminalScreen?,
        text: String,
        mentionedFiles: List<String>,
        stagedAttachments: List<StagedAttachmentItem>,
        inlineMentions: List<InlineMentionRegistration>,
        includeGitDiff: Boolean,
        includeStagedDiff: Boolean,
        includeTerminal: Boolean,
        quotedSnippets: List<QuotedDiffSnippet>,
    ): Pair<List<FfiComposerContextInput>, List<FfiComposerQuoteInput>> {
        val instance = core ?: return emptyList<FfiComposerContextInput>() to emptyList()
        val contexts = mutableListOf<FfiComposerContextInput>()
        val seenFiles = linkedSetOf<String>()
        var hasWorkingDiff = includeGitDiff
        var hasStagedDiff = includeStagedDiff
        var hasTerminal = includeTerminal

        inlineMentions.forEach { mention ->
            if (!text.contains(mention.token)) return@forEach
            when (mention.kind) {
                "file" -> mention.path?.let { p -> if (seenFiles.add(p)) contexts += FfiComposerContextInput.WorkspaceFile(p) }
                "git_diff" -> if (mention.staged) hasStagedDiff = true else hasWorkingDiff = true
                "terminal" -> hasTerminal = true
            }
        }
        mentionedFiles.forEach { path ->
            if (seenFiles.add(path)) contexts += FfiComposerContextInput.WorkspaceFile(path)
        }
        stagedAttachments.forEach { att ->
            contexts += if (att.isImage) {
                FfiComposerContextInput.Image(path = att.path, filename = att.filename)
            } else {
                FfiComposerContextInput.StagedFile(path = att.path, filename = att.filename)
            }
        }
        if (hasWorkingDiff) {
            val diffText = if (!gitStagedMode) gitReview?.rawDiff?.takeIf { it.isNotBlank() } else null
            contexts += FfiComposerContextInput.GitDiff(false, "Working Tree Diff", diffText)
        }
        if (hasStagedDiff) {
            val diffText = if (gitStagedMode) gitReview?.rawDiff?.takeIf { it.isNotBlank() } else null
            contexts += FfiComposerContextInput.GitDiff(true, "Staged Diff", diffText)
        }
        if (hasTerminal) {
            val scr = terminalScreen ?: runCatching { instance.terminalScreen(hostId) }.getOrNull()
            val termLines = scr?.rowsData.orEmpty()
                .map { row -> row.spans.joinToString("") { it.text }.trimEnd() }
                .dropLastWhile { it.isBlank() }
                .takeLast(60)
                .joinToString("\n")
                .take(6_000)
            contexts += FfiComposerContextInput.TerminalOutput("Terminal", termLines)
        }
        val quotes = mutableListOf<FfiComposerQuoteInput>()
        quotedSnippets.forEach { q ->
            if (q.isAssistantExcerpt) {
                contexts += FfiComposerContextInput.AssistantQuote(q.badgeLabel, q.content)
            } else {
                val parsedLine = q.lineLabel.trim().removePrefix("L").toUIntOrNull()
                quotes += FfiComposerQuoteInput(q.path, parsedLine, q.content)
            }
        }
        return contexts to quotes
    }

    fun addFileMention(path: String) {
        _state.update { prev ->
            if (path in prev.composer.mentionedFiles) prev
            else prev.copy(composer = prev.composer.copy(mentionedFiles = prev.composer.mentionedFiles + path))
        }
    }

    fun removeFileMention(path: String) {
        _state.update { prev ->
            prev.copy(composer = prev.composer.copy(mentionedFiles = prev.composer.mentionedFiles - path))
        }
    }

    fun toggleGitDiffContext() {
        _state.update { prev ->
            prev.copy(composer = prev.composer.copy(includeGitDiff = !prev.composer.includeGitDiff))
        }
    }

    fun attachGitDiffContext() {
        _state.update { prev ->
            if (prev.composer.includeGitDiff) prev
            else prev.copy(composer = prev.composer.copy(includeGitDiff = true))
        }
    }

    fun toggleStagedDiffContext() {
        _state.update { prev ->
            prev.copy(composer = prev.composer.copy(includeStagedDiff = !prev.composer.includeStagedDiff))
        }
    }

    fun attachStagedDiffContext() {
        _state.update { prev ->
            if (prev.composer.includeStagedDiff) prev
            else prev.copy(composer = prev.composer.copy(includeStagedDiff = true))
        }
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.fetchGitStatus(hostId, cur.activeCwd) }
        }
    }

    fun toggleTerminalContext() {
        _state.update { prev ->
            prev.copy(composer = prev.composer.copy(includeTerminal = !prev.composer.includeTerminal))
        }
    }

    fun attachTerminalContext() {
        _state.update { prev ->
            if (prev.composer.includeTerminal) prev
            else prev.copy(composer = prev.composer.copy(includeTerminal = true))
        }
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            val scr = runCatching { core?.terminalScreen(hostId) }.getOrNull()
            if (scr != null) {
                _state.update { it.copy(terminalScreen = scr) }
            }
        }
    }

    fun quoteTerminalToComposer() {
        _state.update { prev ->
            prev.copy(
                composer = prev.composer.copy(includeTerminal = true),
                toastMessage = "Attached @terminal to composer",
            )
        }
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            val scr = runCatching { core?.terminalScreen(hostId) }.getOrNull()
            if (scr != null) {
                _state.update { it.copy(terminalScreen = scr) }
            }
        }
    }

    fun setSlashCommand(slash: String?) {
        _state.update { prev ->
            prev.copy(composer = prev.composer.copy(activeSlashCommand = slash))
        }
    }

    fun addQuotedDiffLine(path: String, lineLabel: String, content: String) {
        val snippet = QuotedDiffSnippet(
            path = path,
            lineLabel = lineLabel,
            content = content,
        )
        _state.update { prev ->
            prev.copy(
                composer = prev.composer.copy(quotedSnippets = prev.composer.quotedSnippets + snippet),
                toastMessage = "Quoted ${OrbitFormatters.shortPath(path)}:$lineLabel",
            )
        }
    }

    fun addQuotedAssistantReply(rawReply: String) {
        val cleaned = rawReply.trim()
        if (cleaned.isEmpty()) return
        val firstMeaningfulLine = cleaned
            .lineSequence()
            .map { it.trim() }
            .firstOrNull { it.isNotEmpty() && !it.startsWith("```") }
            ?.trimStart('#', '>', '-', '*', ' ')
            .orEmpty()
        val shortPreview = if (firstMeaningfulLine.length > 22) {
            firstMeaningfulLine.take(22).trimEnd() + "…"
        } else {
            firstMeaningfulLine
        }
        val chipLabel = if (shortPreview.isNotBlank()) "Reply · $shortPreview" else "Quoted reply"
        val excerpt = cleaned.take(1_600)
        val snippet = QuotedDiffSnippet(
            path = "assistant",
            lineLabel = chipLabel,
            content = excerpt,
            isAssistantExcerpt = true,
        )
        _state.update { prev ->
            prev.copy(
                composer = prev.composer.copy(quotedSnippets = prev.composer.quotedSnippets + snippet),
                toastMessage = "Quoted assistant reply",
            )
        }
    }

    fun removeQuotedSnippet(id: String) {
        _state.update { prev ->
            prev.copy(
                composer = prev.composer.copy(
                    quotedSnippets = prev.composer.quotedSnippets.filterNot { it.id == id }
                )
            )
        }
    }

    private fun agentQueueKey(hostId: String, agentId: String): String = "$hostId::$agentId"

    private fun parseSlashDirectiveEnum(raw: String?): FfiSlashDirective? =
        when (raw?.trim()?.lowercase()?.removePrefix("/")) {
            "plan" -> FfiSlashDirective.PLAN
            "goal" -> FfiSlashDirective.GOAL
            "review" -> FfiSlashDirective.REVIEW
            "compact" -> FfiSlashDirective.COMPACT
            "orbit" -> FfiSlashDirective.ORBIT
            "orbit-handoff" -> FfiSlashDirective.ORBIT_HANDOFF
            "orbit-committee" -> FfiSlashDirective.ORBIT_COMMITTEE
            "orbit-advisor" -> FfiSlashDirective.ORBIT_ADVISOR
            else -> null
        }

    private fun composePromptViaCore(
        hostId: String,
        activeCwd: String,
        provider: FfiProviderKind,
        gitReview: FfiGitReview?,
        gitStagedMode: Boolean,
        terminalScreen: FfiTerminalScreen?,
        text: String,
        mentionedFiles: List<String>,
        stagedAttachments: List<StagedAttachmentItem>,
        inlineMentions: List<InlineMentionRegistration>,
        includeGitDiff: Boolean,
        includeStagedDiff: Boolean,
        includeTerminal: Boolean,
        activeSlashCommand: String?,
        quotedSnippets: List<QuotedDiffSnippet>,
    ): FfiComposedPrompt? {
        val instance = core ?: return null
        val contexts = mutableListOf<FfiComposerContextInput>()
        val seenFiles = linkedSetOf<String>()
        var hasWorkingDiff = includeGitDiff
        var hasStagedDiff = includeStagedDiff
        var hasTerminal = includeTerminal

        inlineMentions.forEach { mention ->
            if (!text.contains(mention.token)) return@forEach
            when (mention.kind) {
                "file" -> mention.path?.let { p -> if (seenFiles.add(p)) contexts += FfiComposerContextInput.WorkspaceFile(p) }
                "git_diff" -> if (mention.staged) hasStagedDiff = true else hasWorkingDiff = true
                "terminal" -> hasTerminal = true
            }
        }

        mentionedFiles.forEach { path ->
            if (seenFiles.add(path)) {
                contexts += FfiComposerContextInput.WorkspaceFile(path)
            }
        }

        stagedAttachments.forEach { att ->
            contexts += if (att.isImage) {
                FfiComposerContextInput.Image(path = att.path, filename = att.filename)
            } else {
                FfiComposerContextInput.StagedFile(path = att.path, filename = att.filename)
            }
        }

        if (hasWorkingDiff) {
            val diffText = if (!gitStagedMode) gitReview?.rawDiff?.takeIf { it.isNotBlank() } else null
            contexts += FfiComposerContextInput.GitDiff(
                staged = false,
                label = "Working Tree Diff",
                diffText = diffText,
            )
        }
        if (hasStagedDiff) {
            val diffText = if (gitStagedMode) gitReview?.rawDiff?.takeIf { it.isNotBlank() } else null
            contexts += FfiComposerContextInput.GitDiff(
                staged = true,
                label = "Staged Diff",
                diffText = diffText,
            )
        }
        if (hasTerminal) {
            val scr = terminalScreen ?: runCatching { instance.terminalScreen(hostId) }.getOrNull()
            val termLines = scr?.rowsData.orEmpty()
                .map { row -> row.spans.joinToString("") { it.text }.trimEnd() }
                .dropLastWhile { it.isBlank() }
                .takeLast(60)
                .joinToString("\n")
                .take(6_000)
            contexts += FfiComposerContextInput.TerminalOutput(
                label = "Terminal",
                content = termLines,
            )
        }

        val quotes = mutableListOf<FfiComposerQuoteInput>()
        quotedSnippets.forEach { q ->
            if (q.isAssistantExcerpt) {
                contexts += FfiComposerContextInput.AssistantQuote(
                    label = q.badgeLabel,
                    content = q.content,
                )
            } else {
                val parsedLine = q.lineLabel.trim().removePrefix("L").toUIntOrNull()
                quotes += FfiComposerQuoteInput(
                    path = q.path,
                    lineNumber = parsedLine,
                    code = q.content,
                )
            }
        }

        return runCatching {
            instance.composePrompt(
                FfiComposePromptRequest(
                    provider = provider,
                    rawText = text,
                    explicitDirective = parseSlashDirectiveEnum(activeSlashCommand),
                    hostId = hostId,
                    cwd = activeCwd,
                    contexts = contexts,
                    quotes = quotes,
                    pastes = emptyList(),
                )
            )
        }.getOrNull()
    }

    private val isDispatchingPrompt = AtomicBoolean(false)

    private fun clearDraftForScope(
        hostId: String,
        agentId: String?,
        isNewSession: Boolean,
        draftSnapshot: ComposerDraftState,
        clearAttachments: Boolean,
        toast: String? = null,
    ) {
        val scopeKey = composerScopeKey(hostId, agentId, isNewSession)
        if (scopeKey != null) {
            composerDraftsByScope.remove(scopeKey)
        }
        var nextComposerForPublish: ComposerDraftState = draftSnapshot.copy(
            text = "",
            activeSlashCommand = null,
        )
        _state.update { prev ->
            val sameScope = prev.selectedHostId == hostId &&
                prev.isNewSessionMode == isNewSession &&
                (if (isNewSession) prev.selectedAgentId == null else prev.selectedAgentId == agentId)
            val nextExtrasMap = if (clearAttachments && scopeKey != null) {
                prev.composerExtrasByScope - scopeKey
            } else {
                prev.composerExtrasByScope
            }
            val nextComposer = if (
                sameScope &&
                prev.composer.text == draftSnapshot.text &&
                prev.composer.activeSlashCommand == draftSnapshot.activeSlashCommand
            ) {
                if (clearAttachments) {
                    prev.composer.copy(
                        text = "",
                        mentionedFiles = emptyList(),
                        stagedAttachments = emptyList(),
                        inlineMentions = emptyList(),
                        includeGitDiff = false,
                        includeStagedDiff = false,
                        includeTerminal = false,
                        activeSlashCommand = null,
                        quotedSnippets = emptyList(),
                    )
                } else {
                    prev.composer.copy(text = "", activeSlashCommand = null)
                }
            } else {
                prev.composer
            }
            if (sameScope) {
                nextComposerForPublish = nextComposer
            }
            if (toast != null) {
                prev.copy(
                    composer = nextComposer,
                    composerExtrasByScope = nextExtrasMap,
                    toastMessage = toast,
                )
            } else {
                prev.copy(
                    composer = nextComposer,
                    composerExtrasByScope = nextExtrasMap,
                )
            }
        }
        publishLiveComposerDraft(
            hostId = hostId,
            agentId = if (isNewSession) null else agentId,
            isNewSession = isNewSession,
            text = "",
            composer = nextComposerForPublish,
            immediate = true,
        )
    }

    fun enqueueComposerPrompt() {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        if (cur.isNewSessionMode || cur.selectedAgentId == null) {
            submitComposerPrompt()
            return
        }
        val agentId = cur.selectedAgentId
        // Re-verify active scope matches before reading composer state
        val verified = _state.value
        if (verified.selectedHostId != hostId || verified.isNewSessionMode || verified.selectedAgentId != agentId) {
            return
        }
        val draft = verified.composer
        if (draft.isStagingAttachment || !draft.canSend) return
        if (!isDispatchingPrompt.compareAndSet(false, true)) return

        viewModelScope.launch(Dispatchers.IO) {
            try {
                val supportsV2 = verified.hostDetail?.host?.supportsCommandKernelV2 == true
                val managedSkills = verified.hostDetail?.managedSkills.orEmpty()
                val providerForCompose = verified.activeAgent?.provider ?: draft.provider
                val trimmedText = draft.text.trim()
                val isSlashCandidate = !draft.activeSlashCommand.isNullOrBlank() || trimmedText.startsWith("/")

                val needsGitDiff = (!supportsV2 && (
                    draft.activeSlashCommand.equals("/review", ignoreCase = true) ||
                        matchesLeadingSlashCommand(draft.text, "/review")
                    )) ||
                    draft.includeGitDiff || draft.includeStagedDiff ||
                    draft.inlineMentions.any { it.kind == "git_diff" && draft.text.contains(it.token) }
                var effectiveReview = verified.gitReview
                if (needsGitDiff && (effectiveReview == null || !OrbitFormatters.pathsEquivalent(effectiveReview.cwd, verified.activeCwd))) {
                    runCatching { core?.fetchGitStatus(hostId, verified.activeCwd) }
                    runCatching { core?.fetchGitDiff(hostId, verified.activeCwd, null, draft.includeStagedDiff || verified.gitStagedMode) }
                    effectiveReview = runCatching { core?.gitReview(hostId, verified.activeCwd, null) }.getOrNull() ?: effectiveReview
                }

                var resolvedPlan: FfiResolvedSlashPlan? = null
                if (isSlashCandidate) {
                    val (ctxInputs, quoteInputs) = buildComposerContextAndQuoteInputs(
                        hostId = hostId,
                        gitReview = effectiveReview,
                        gitStagedMode = verified.gitStagedMode,
                        terminalScreen = verified.terminalScreen,
                        text = draft.text,
                        mentionedFiles = draft.mentionedFiles,
                        stagedAttachments = draft.stagedAttachments,
                        inlineMentions = draft.inlineMentions,
                        includeGitDiff = draft.includeGitDiff,
                        includeStagedDiff = draft.includeStagedDiff,
                        includeTerminal = draft.includeTerminal,
                        quotedSnippets = draft.quotedSnippets,
                    )
                    val slashRaw = if (!draft.activeSlashCommand.isNullOrBlank()) {
                        val prefix = if (draft.activeSlashCommand.startsWith("/")) draft.activeSlashCommand else "/${draft.activeSlashCommand}"
                        if (trimmedText.isEmpty()) prefix else "$prefix ${draft.text}"
                    } else {
                        draft.text
                    }
                    resolvedPlan = runCatching {
                        core?.resolveSlashInput(
                            FfiResolveSlashInputRequest(
                                hostId = hostId,
                                cwd = verified.activeCwd,
                                agentId = agentId,
                                acpAgentId = verified.activeAgent?.acpAgentId,
                                rawText = slashRaw,
                                contexts = ctxInputs,
                                quotes = quoteInputs,
                                pastes = emptyList(),
                                platform = FfiClientPlatform.ANDROID,
                                isDraftSession = false,
                                isFromHuman = true,
                                provider = providerForCompose,
                                activeMode = verified.activeAgent?.mode ?: draft.mode,
                                fastModeEnabled = verified.activeAgent?.fastMode ?: draft.fastMode,
                                supportsCommandKernelV2 = supportsV2,
                                managedSkills = managedSkills,
                            )
                        )
                    }.getOrNull()
                }

                if (resolvedPlan != null && handleLocalResolvedSlashPlan(
                        hostId = hostId,
                        sourceAgentId = agentId,
                        isNewSession = false,
                        draft = draft,
                        cur = verified,
                        resolvedPlan = resolvedPlan,
                    )
                ) {
                    return@launch
                }

                val preview: FfiComposedPrompt = if (resolvedPlan != null && resolvedPlan.kind == "send_prompt") {
                    val inferredDir = parseSlashDirectiveEnum(draft.activeSlashCommand)
                        ?: parseSlashDirectiveEnum(resolvedPlan.leadingCommand)
                    FfiComposedPrompt(
                        wirePrompt = resolvedPlan.wirePrompt,
                        displayPrompt = resolvedPlan.displayPrompt,
                        badges = resolvedPlan.badges,
                        effectiveDirective = inferredDir,
                        isCompact = false,
                        isBtw = false,
                        btwQuestion = null,
                        isFork = false,
                        forkWorktree = false,
                        forkBranch = null,
                        forkPrompt = null,
                        fastModeAction = null,
                        isEmpty = resolvedPlan.wirePrompt.isBlank() &&
                            resolvedPlan.displayPrompt.isBlank() &&
                            resolvedPlan.badges.isEmpty() &&
                            resolvedPlan.commandInvocation == null,
                    )
                } else {
                    composePromptViaCore(
                        hostId = hostId,
                        activeCwd = verified.activeCwd,
                        provider = providerForCompose,
                        gitReview = effectiveReview,
                        gitStagedMode = verified.gitStagedMode,
                        terminalScreen = verified.terminalScreen,
                        text = draft.text,
                        mentionedFiles = draft.mentionedFiles,
                        stagedAttachments = draft.stagedAttachments,
                        inlineMentions = draft.inlineMentions,
                        includeGitDiff = draft.includeGitDiff,
                        includeStagedDiff = draft.includeStagedDiff,
                        includeTerminal = draft.includeTerminal,
                        activeSlashCommand = draft.activeSlashCommand,
                        quotedSnippets = draft.quotedSnippets,
                    ) ?: return@launch
                }
                if (preview.isEmpty) return@launch
                if (preview.isBtw) {
                    clearDraftForScope(hostId, agentId, false, draft, clearAttachments = false)
                    requestSheet("btw")
                    preview.btwQuestion?.trim()?.takeIf { it.isNotEmpty() }?.let { submitSideQuestion(it) }
                    return@launch
                }
                preview.fastModeAction?.let { action ->
                    clearDraftForScope(hostId, agentId, false, draft, clearAttachments = false)
                    when (action) {
                        FfiFastModeSlashAction.TOGGLE -> toggleFastMode()
                        FfiFastModeSlashAction.ENABLE -> setFastMode(true)
                        FfiFastModeSlashAction.DISABLE -> setFastMode(false)
                    }
                    return@launch
                }
                if (preview.isFork) {
                    clearDraftForScope(hostId, agentId, false, draft, clearAttachments = false)
                    forkActiveAgent(
                        worktree = preview.forkWorktree,
                        branch = preview.forkBranch,
                        title = null,
                        initialPrompt = preview.forkPrompt,
                    )
                    return@launch
                }
                if (preview.isCompact) {
                    clearDraftForScope(hostId, agentId, false, draft, clearAttachments = false)
                    submitSlashCompact(preview.displayPrompt)
                    return@launch
                }

                if (preview.effectiveDirective == FfiSlashDirective.GOAL && !supportsV2) {
                    val goalObjective = preview.displayPrompt.trim()
                    if (goalObjective.isNotEmpty()) {
                        runCatching {
                            core?.startGoal(
                                StartGoalRunRequest(
                                    hostId = hostId,
                                    agentId = agentId,
                                    objective = goalObjective,
                                    criteria = emptyList(),
                                    verifyCommand = null,
                                    maxIterations = null,
                                    maxDurationSecs = null,
                                    replaceExisting = false,
                                    dispatchInitialPrompt = false,
                                )
                            )
                        }
                        reloadHostDetailIfSelected(hostId)
                    }
                }

                val commandInvocation = if (supportsV2) resolvedPlan?.commandInvocation else null
                val item = QueuedPromptItem(
                    text = draft.text,
                    previewText = preview.displayPrompt.lineSequence().firstOrNull()?.trim().orEmpty()
                        .ifBlank { preview.badges.joinToString(" ") { it.label } },
                    mentionedFiles = draft.mentionedFiles,
                    stagedAttachments = draft.stagedAttachments,
                    inlineMentions = draft.inlineMentions,
                    includeGitDiff = draft.includeGitDiff,
                    includeStagedDiff = draft.includeStagedDiff,
                    includeTerminal = draft.includeTerminal,
                    activeSlashCommand = draft.activeSlashCommand,
                    quotedSnippets = draft.quotedSnippets,
                    commandInvocation = commandInvocation,
                )

                val key = agentQueueKey(hostId, agentId)
                val useServerQueue = verified.selectedHost?.supportsServerQueue == true
                if (!useServerQueue) {
                    runningAgentKeys.add(key)
                }

                _state.update { prev ->
                    val updatedList = prev.queuedPromptsByAgent[key].orEmpty() + item
                    prev.copy(queuedPromptsByAgent = prev.queuedPromptsByAgent + (key to updatedList))
                }
                clearDraftForScope(
                    hostId = hostId,
                    agentId = agentId,
                    isNewSession = false,
                    draftSnapshot = draft,
                    clearAttachments = true,
                    toast = "Queued next prompt",
                )

                if (useServerQueue) {
                    runCatching {
                        core?.enqueuePrompt(
                            hostId = hostId,
                            agentId = agentId,
                            prompt = preview.wirePrompt,
                            displayPrompt = preview.displayPrompt,
                            badges = preview.badges,
                            queueId = item.id,
                            commandInvocation = commandInvocation,
                        )
                    }
                }
            } finally {
                isDispatchingPrompt.set(false)
            }
        }
    }

    fun removeQueuedPrompt(itemId: String) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val agentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode } ?: return
        val key = agentQueueKey(hostId, agentId)
        val useServerQueue = cur.selectedHost?.supportsServerQueue == true
        _state.update { prev ->
            val remaining = prev.queuedPromptsByAgent[key].orEmpty().filterNot { it.id == itemId }
            val nextMap = if (remaining.isEmpty()) {
                prev.queuedPromptsByAgent - key
            } else {
                prev.queuedPromptsByAgent + (key to remaining)
            }
            prev.copy(queuedPromptsByAgent = nextMap)
        }
        if (useServerQueue) {
            viewModelScope.launch(Dispatchers.IO) {
                runCatching { core?.removeQueuedPrompt(hostId, agentId, itemId) }
            }
        }
    }

    fun editQueuedPrompt(itemId: String) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val agentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode } ?: return
        val key = agentQueueKey(hostId, agentId)
        val scopeKey = composerScopeKey(hostId, agentId, false)
        val useServerQueue = cur.selectedHost?.supportsServerQueue == true
        val target = cur.activeQueuedPrompts.firstOrNull { it.id == itemId } ?: return
        if (scopeKey != null) {
            if (target.text.isEmpty()) composerDraftsByScope.remove(scopeKey)
            else composerDraftsByScope[scopeKey] = target.text
        }
        var publishedComposer: ComposerDraftState? = null
        _state.update { prev ->
            val remaining = prev.queuedPromptsByAgent[key].orEmpty().filterNot { it.id == itemId }
            val nextMap = if (remaining.isEmpty()) {
                prev.queuedPromptsByAgent - key
            } else {
                prev.queuedPromptsByAgent + (key to remaining)
            }
            val sameScope = prev.selectedHostId == hostId && !prev.isNewSessionMode && prev.selectedAgentId == agentId
            val nextComposer = if (sameScope) {
                prev.composer.copy(
                    text = target.text,
                    mentionedFiles = target.mentionedFiles,
                    stagedAttachments = target.stagedAttachments,
                    inlineMentions = target.inlineMentions,
                    includeGitDiff = target.includeGitDiff,
                    includeStagedDiff = target.includeStagedDiff,
                    includeTerminal = target.includeTerminal,
                    activeSlashCommand = target.activeSlashCommand,
                    quotedSnippets = target.quotedSnippets,
                )
            } else {
                prev.composer
            }
            if (sameScope) {
                publishedComposer = nextComposer
            }
            prev.copy(
                queuedPromptsByAgent = nextMap,
                composer = nextComposer,
            )
        }
        if (target.text.isEmpty()) {
            clearDraftForScope(
                hostId = hostId,
                agentId = agentId,
                isNewSession = false,
                draftSnapshot = publishedComposer ?: cur.composer.copy(text = ""),
                clearAttachments = false,
            )
        } else {
            publishLiveComposerDraft(
                hostId = hostId,
                agentId = agentId,
                isNewSession = false,
                text = target.text,
                composer = publishedComposer ?: cur.composer.copy(text = target.text),
                immediate = true,
            )
        }
        if (useServerQueue) {
            viewModelScope.launch(Dispatchers.IO) {
                runCatching { core?.removeQueuedPrompt(hostId, agentId, itemId) }
            }
        }
    }

    fun sendQueuedPromptNow(itemId: String) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val agentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode } ?: return
        val key = agentQueueKey(hostId, agentId)
        val useServerQueue = cur.selectedHost?.supportsServerQueue == true
        val target = cur.activeQueuedPrompts.firstOrNull { it.id == itemId } ?: return
        _state.update { prev ->
            val remaining = prev.queuedPromptsByAgent[key].orEmpty().filterNot { it.id == itemId }
            val nextMap = if (remaining.isEmpty()) {
                prev.queuedPromptsByAgent - key
            } else {
                prev.queuedPromptsByAgent + (key to remaining)
            }
            prev.copy(queuedPromptsByAgent = nextMap)
        }
        viewModelScope.launch(Dispatchers.IO) {
            if (useServerQueue) {
                runCatching { core?.flushQueuedPromptNow(hostId, agentId, itemId) }
            } else {
                dispatchQueuedPromptItem(hostId, agentId, target)
            }
        }
    }

    private fun drainNextQueuedPromptIfSettled(hostId: String, agentId: String) {
        val host = _state.value.hosts.firstOrNull { it.hostId == hostId }
        if (host?.supportsServerQueue == true) return
        val key = agentQueueKey(hostId, agentId)
        if (!drainingAgentKeys.add(key)) return
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val cur = _state.value
                val detail = cur.hostDetail?.takeIf { it.host.hostId == hostId }
                    ?: runCatching { core?.hostDetail(hostId) }.getOrNull()
                val targetAgent = detail?.agents?.firstOrNull { it.agentId == agentId }
                if (targetAgent != null && (
                        targetAgent.isAwaitingPermission ||
                            targetAgent.isBackgroundWaiting() ||
                            targetAgent.isSessionInFlight()
                        )
                ) {
                    return@launch
                }
                var popped: QueuedPromptItem? = null
                _state.update { prev ->
                    popped = null
                    val currentQueue = prev.queuedPromptsByAgent[key].orEmpty()
                    if (currentQueue.isEmpty()) {
                        prev
                    } else {
                        popped = currentQueue.first()
                        val remaining = currentQueue.drop(1)
                        val nextMap = if (remaining.isEmpty()) {
                            prev.queuedPromptsByAgent - key
                        } else {
                            prev.queuedPromptsByAgent + (key to remaining)
                        }
                        prev.copy(queuedPromptsByAgent = nextMap)
                    }
                }
                val nextItem = popped ?: return@launch
                dispatchQueuedPromptItem(hostId, agentId, nextItem)
            } finally {
                drainingAgentKeys.remove(key)
            }
        }
    }

    private fun matchesLeadingSlashCommand(text: String, command: String): Boolean {
        val trimmed = text.trim()
        if (!trimmed.startsWith(command, ignoreCase = true)) return false
        return trimmed.length == command.length || trimmed[command.length].isWhitespace()
    }

    private fun restorePoppedQueuedPrompt(key: String, item: QueuedPromptItem) {
        _state.update { prev ->
            val existing = prev.queuedPromptsByAgent[key].orEmpty()
            if (existing.any { it.id == item.id }) {
                prev
            } else {
                prev.copy(
                    queuedPromptsByAgent = prev.queuedPromptsByAgent + (key to (listOf(item) + existing))
                )
            }
        }
    }

    private fun dispatchQueuedPromptItem(hostId: String, agentId: String, item: QueuedPromptItem) {
        val cur = _state.value
        val key = agentQueueKey(hostId, agentId)
        val detailForHost = cur.hostDetail?.takeIf { it.host.hostId == hostId }
            ?: runCatching { core?.hostDetail(hostId) }.getOrNull()
        val targetAgent = detailForHost?.agents?.firstOrNull { it.agentId == agentId }
            ?: cur.agentStage?.takeIf { it.hostId == hostId }?.agent?.takeIf { it.agentId == agentId }
        val targetCwd = targetAgent?.cwd?.takeIf { it.isNotBlank() }
            ?: cur.activeCwd.takeIf { cur.selectedHostId == hostId && it.isNotBlank() }
            ?: "~"
        val targetProvider = targetAgent?.provider
            ?: cur.activeAgent?.takeIf { cur.selectedHostId == hostId && it.agentId == agentId }?.provider
            ?: cur.composer.provider

        val supportsV2 = detailForHost?.host?.supportsCommandKernelV2 == true
        val managedSkills = detailForHost?.managedSkills.orEmpty()
        val trimmedItemText = item.text.trim()
        val isSlashCandidate = !item.activeSlashCommand.isNullOrBlank() || trimmedItemText.startsWith("/")
        val needsGitDiff = (!supportsV2 && (
            item.activeSlashCommand.equals("/review", ignoreCase = true) ||
                matchesLeadingSlashCommand(item.text, "/review")
            )) ||
            item.includeGitDiff || item.includeStagedDiff ||
            item.inlineMentions.any { it.kind == "git_diff" && item.text.contains(it.token) }
        var effectiveReview = cur.gitReview?.takeIf {
            cur.selectedHostId == hostId && OrbitFormatters.pathsEquivalent(it.cwd, targetCwd)
        }
        if (needsGitDiff && effectiveReview == null) {
            runCatching { core?.fetchGitStatus(hostId, targetCwd) }
            runCatching { core?.fetchGitDiff(hostId, targetCwd, null, item.includeStagedDiff || cur.gitStagedMode) }
            effectiveReview = runCatching { core?.gitReview(hostId, targetCwd, null) }.getOrNull() ?: effectiveReview
        }
        var resolvedPlan: FfiResolvedSlashPlan? = null
        if (isSlashCandidate) {
            val (ctxInputs, quoteInputs) = buildComposerContextAndQuoteInputs(
                hostId = hostId,
                gitReview = effectiveReview,
                gitStagedMode = cur.gitStagedMode,
                terminalScreen = cur.terminalScreen?.takeIf { cur.selectedHostId == hostId },
                text = item.text,
                mentionedFiles = item.mentionedFiles,
                stagedAttachments = item.stagedAttachments,
                inlineMentions = item.inlineMentions,
                includeGitDiff = item.includeGitDiff,
                includeStagedDiff = item.includeStagedDiff,
                includeTerminal = item.includeTerminal,
                quotedSnippets = item.quotedSnippets,
            )
            val slashRaw = if (!item.activeSlashCommand.isNullOrBlank()) {
                val prefix = if (item.activeSlashCommand.startsWith("/")) item.activeSlashCommand else "/${item.activeSlashCommand}"
                if (trimmedItemText.isEmpty()) prefix else "$prefix ${item.text}"
            } else {
                item.text
            }
            resolvedPlan = runCatching {
                core?.resolveSlashInput(
                    FfiResolveSlashInputRequest(
                        hostId = hostId,
                        cwd = targetCwd,
                        agentId = agentId,
                        acpAgentId = targetAgent?.acpAgentId,
                        rawText = slashRaw,
                        contexts = ctxInputs,
                        quotes = quoteInputs,
                        pastes = emptyList(),
                        platform = FfiClientPlatform.ANDROID,
                        isDraftSession = false,
                        isFromHuman = true,
                        provider = targetProvider,
                        activeMode = targetAgent?.mode ?: cur.composer.mode,
                        fastModeEnabled = targetAgent?.fastMode ?: cur.composer.fastMode,
                        supportsCommandKernelV2 = supportsV2,
                        managedSkills = managedSkills,
                    )
                )
            }.getOrNull()
        }
        val composed: FfiComposedPrompt? = if (resolvedPlan != null && resolvedPlan.kind == "send_prompt") {
            val inferredDir = parseSlashDirectiveEnum(item.activeSlashCommand)
                ?: parseSlashDirectiveEnum(resolvedPlan.leadingCommand)
            FfiComposedPrompt(
                wirePrompt = resolvedPlan.wirePrompt,
                displayPrompt = resolvedPlan.displayPrompt,
                badges = resolvedPlan.badges,
                effectiveDirective = inferredDir,
                isCompact = false,
                isBtw = false,
                btwQuestion = null,
                isFork = false,
                forkWorktree = false,
                forkBranch = null,
                forkPrompt = null,
                fastModeAction = null,
                isEmpty = resolvedPlan.wirePrompt.isBlank() &&
                    resolvedPlan.displayPrompt.isBlank() &&
                    resolvedPlan.badges.isEmpty() &&
                    resolvedPlan.commandInvocation == null,
            )
        } else {
            composePromptViaCore(
                hostId = hostId,
                activeCwd = targetCwd,
                provider = targetProvider,
                gitReview = effectiveReview,
                gitStagedMode = cur.gitStagedMode,
                terminalScreen = cur.terminalScreen?.takeIf { cur.selectedHostId == hostId },
                text = item.text,
                mentionedFiles = item.mentionedFiles,
                stagedAttachments = item.stagedAttachments,
                inlineMentions = item.inlineMentions,
                includeGitDiff = item.includeGitDiff,
                includeStagedDiff = item.includeStagedDiff,
                includeTerminal = item.includeTerminal,
                activeSlashCommand = item.activeSlashCommand,
                quotedSnippets = item.quotedSnippets,
            )
        }
        if (composed == null) {
            restorePoppedQueuedPrompt(key, item)
            return
        }
        val resolvedInv = if (supportsV2) (resolvedPlan?.commandInvocation ?: item.commandInvocation) else null
        if (composed.isEmpty && resolvedInv == null) return
        if (composed.isBtw) return
        try {
            runningAgentKeys.add(key)
            val activeCore = core ?: throw IllegalStateException("Orbit core is not ready")
            activeCore.sendPromptRequest(
                FfiSendPromptRequest(
                    hostId = hostId,
                    agentId = agentId,
                    prompt = composed.wirePrompt,
                    displayPrompt = composed.displayPrompt,
                    badges = composed.badges,
                    commandInvocation = resolvedInv,
                )
            )
            if (_state.value.selectedHostId == hostId && _state.value.selectedAgentId == agentId) {
                reloadStageInternal(hostId, agentId)
            }
        } catch (t: Throwable) {
            runningAgentKeys.remove(key)
            restorePoppedQueuedPrompt(key, item)
            _state.update { it.copy(lastError = extractErrorMessage(t, "Failed to send queued prompt")) }
        }
    }

    fun submitComposerPrompt() {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val isNewSession = cur.isNewSessionMode || cur.selectedAgentId == null
        val sourceAgentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode }
        val draft = cur.composer
        if (draft.isStagingAttachment || !draft.canSend) return
        if (!isDispatchingPrompt.compareAndSet(false, true)) return

        viewModelScope.launch(Dispatchers.IO) {
            try {
                val supportsV2 = cur.hostDetail?.host?.supportsCommandKernelV2 == true
                val managedSkills = cur.hostDetail?.managedSkills.orEmpty()
                val providerForCompose = cur.activeAgent?.provider ?: draft.provider
                val trimmedText = draft.text.trim()
                val isSlashCandidate = !draft.activeSlashCommand.isNullOrBlank() || trimmedText.startsWith("/")

                val needsGitDiff = (!supportsV2 && (
                    draft.activeSlashCommand.equals("/review", ignoreCase = true) ||
                        matchesLeadingSlashCommand(draft.text, "/review")
                    )) ||
                    draft.includeGitDiff || draft.includeStagedDiff ||
                    draft.inlineMentions.any { it.kind == "git_diff" && draft.text.contains(it.token) }
                var effectiveReview = cur.gitReview
                if (needsGitDiff && (effectiveReview == null || !OrbitFormatters.pathsEquivalent(effectiveReview.cwd, cur.activeCwd))) {
                    runCatching { core?.fetchGitStatus(hostId, cur.activeCwd) }
                    runCatching { core?.fetchGitDiff(hostId, cur.activeCwd, null, draft.includeStagedDiff || cur.gitStagedMode) }
                    effectiveReview = runCatching { core?.gitReview(hostId, cur.activeCwd, null) }.getOrNull() ?: effectiveReview
                }

                var resolvedPlan: FfiResolvedSlashPlan? = null
                if (isSlashCandidate) {
                    val (ctxInputs, quoteInputs) = buildComposerContextAndQuoteInputs(
                        hostId = hostId,
                        gitReview = effectiveReview,
                        gitStagedMode = cur.gitStagedMode,
                        terminalScreen = cur.terminalScreen,
                        text = draft.text,
                        mentionedFiles = draft.mentionedFiles,
                        stagedAttachments = draft.stagedAttachments,
                        inlineMentions = draft.inlineMentions,
                        includeGitDiff = draft.includeGitDiff,
                        includeStagedDiff = draft.includeStagedDiff,
                        includeTerminal = draft.includeTerminal,
                        quotedSnippets = draft.quotedSnippets,
                    )
                    val slashRaw = if (!draft.activeSlashCommand.isNullOrBlank()) {
                        val prefix = if (draft.activeSlashCommand.startsWith("/")) draft.activeSlashCommand else "/${draft.activeSlashCommand}"
                        if (trimmedText.isEmpty()) prefix else "$prefix ${draft.text}"
                    } else {
                        draft.text
                    }
                    resolvedPlan = runCatching {
                        core?.resolveSlashInput(
                            FfiResolveSlashInputRequest(
                                hostId = hostId,
                                cwd = cur.activeCwd,
                                agentId = sourceAgentId,
                                acpAgentId = cur.activeAgent?.acpAgentId,
                                rawText = slashRaw,
                                contexts = ctxInputs,
                                quotes = quoteInputs,
                                pastes = emptyList(),
                                platform = FfiClientPlatform.ANDROID,
                                isDraftSession = sourceAgentId == null,
                                isFromHuman = true,
                                provider = providerForCompose,
                                activeMode = cur.activeAgent?.mode ?: draft.mode,
                                fastModeEnabled = cur.activeAgent?.fastMode ?: draft.fastMode,
                                supportsCommandKernelV2 = supportsV2,
                                managedSkills = managedSkills,
                            )
                        )
                    }.getOrNull()
                }

                if (resolvedPlan != null && handleLocalResolvedSlashPlan(
                        hostId = hostId,
                        sourceAgentId = sourceAgentId,
                        isNewSession = isNewSession,
                        draft = draft,
                        cur = cur,
                        resolvedPlan = resolvedPlan,
                    )
                ) {
                    return@launch
                }

                val composed: FfiComposedPrompt = if (resolvedPlan != null && resolvedPlan.kind == "send_prompt") {
                    val inferredDir = parseSlashDirectiveEnum(draft.activeSlashCommand)
                        ?: parseSlashDirectiveEnum(resolvedPlan.leadingCommand)
                    FfiComposedPrompt(
                        wirePrompt = resolvedPlan.wirePrompt,
                        displayPrompt = resolvedPlan.displayPrompt,
                        badges = resolvedPlan.badges,
                        effectiveDirective = inferredDir,
                        isCompact = false,
                        isBtw = false,
                        btwQuestion = null,
                        isFork = false,
                        forkWorktree = false,
                        forkBranch = null,
                        forkPrompt = null,
                        fastModeAction = null,
                        isEmpty = resolvedPlan.wirePrompt.isBlank() &&
                            resolvedPlan.displayPrompt.isBlank() &&
                            resolvedPlan.badges.isEmpty() &&
                            resolvedPlan.commandInvocation == null,
                    )
                } else {
                    composePromptViaCore(
                        hostId = hostId,
                        activeCwd = cur.activeCwd,
                        provider = providerForCompose,
                        gitReview = effectiveReview,
                        gitStagedMode = cur.gitStagedMode,
                        terminalScreen = cur.terminalScreen,
                        text = draft.text,
                        mentionedFiles = draft.mentionedFiles,
                        stagedAttachments = draft.stagedAttachments,
                        inlineMentions = draft.inlineMentions,
                        includeGitDiff = draft.includeGitDiff,
                        includeStagedDiff = draft.includeStagedDiff,
                        includeTerminal = draft.includeTerminal,
                        activeSlashCommand = draft.activeSlashCommand,
                        quotedSnippets = draft.quotedSnippets,
                    ) ?: return@launch
                }
                if (composed.isEmpty) return@launch
                if (composed.isBtw) {
                    clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                    requestSheet("btw")
                    composed.btwQuestion?.trim()?.takeIf { it.isNotEmpty() }?.let { submitSideQuestion(it) }
                    return@launch
                }
                composed.fastModeAction?.let { action ->
                    clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                    when (action) {
                        FfiFastModeSlashAction.TOGGLE -> toggleFastMode()
                        FfiFastModeSlashAction.ENABLE -> setFastMode(true)
                        FfiFastModeSlashAction.DISABLE -> setFastMode(false)
                    }
                    return@launch
                }
                if (composed.isFork) {
                    clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                    forkActiveAgent(
                        worktree = composed.forkWorktree,
                        branch = composed.forkBranch,
                        title = null,
                        initialPrompt = composed.forkPrompt,
                    )
                    return@launch
                }
                if (composed.isCompact) {
                    clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                    submitSlashCompact(composed.displayPrompt)
                    return@launch
                }

                // Clear composer text, per-scope draft map, and synced live draft before network dispatch
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = true)
                val commandInvocation = if (supportsV2) resolvedPlan?.commandInvocation else null
                val modeOverride = if (!supportsV2) resolvedPlan?.effectiveModeOverride else null

                if (sourceAgentId == null) {
                    val createdId = core?.createSession(
                        FfiCreateSessionRequest(
                            hostId = hostId,
                            cwd = cur.activeCwd.ifBlank { "~" },
                            extraDirs = draft.extraDirs,
                            provider = draft.provider,
                            acpAgentId = null,
                            model = draft.model,
                            effort = draft.effort,
                            fastMode = draft.fastMode,
                            mode = modeOverride ?: draft.mode,
                            initialPrompt = composed.wirePrompt,
                            initialDisplayPrompt = composed.displayPrompt,
                            initialBadges = composed.badges,
                            worktreeBranch = draft.worktreeBranch?.takeIf { it.isNotBlank() }
                                ?: if (cur.draftUseWorktree) "auto" else null,
                            commandInvocation = commandInvocation,
                        )
                    )
                    if (!createdId.isNullOrBlank()) {
                        runningAgentKeys.add(agentQueueKey(hostId, createdId))
                        _state.update { prev ->
                            if (prev.selectedHostId == hostId && prev.isNewSessionMode) {
                                prev.copy(
                                    selectedAgentId = createdId,
                                    isNewSessionMode = false,
                                    contextOccupancy = null,
                                )
                            } else {
                                prev
                            }
                        }
                        runCatching { core?.openAgentTimeline(hostId, createdId) }
                        reloadHostDetailIfSelected(hostId)
                        reloadStageInternal(hostId, createdId)
                    }
                } else if (cur.isActiveAgentRunning || cur.activeAgent?.isAwaitingPermission == true) {
                    if (composed.effectiveDirective == FfiSlashDirective.GOAL && !supportsV2) {
                        val goalObjective = composed.displayPrompt.trim()
                        if (goalObjective.isNotEmpty()) {
                            runCatching {
                                core?.startGoal(
                                    StartGoalRunRequest(
                                        hostId = hostId,
                                        agentId = sourceAgentId,
                                        objective = goalObjective,
                                        criteria = emptyList(),
                                        verifyCommand = null,
                                        maxIterations = null,
                                        maxDurationSecs = null,
                                        replaceExisting = false,
                                        dispatchInitialPrompt = false,
                                    )
                                )
                            }
                            reloadHostDetailIfSelected(hostId)
                        }
                    }
                    val useServerQueue = cur.selectedHost?.supportsServerQueue == true
                    val queueItem = QueuedPromptItem(
                        text = draft.text,
                        previewText = composed.displayPrompt.lineSequence().firstOrNull()?.trim().orEmpty()
                            .ifBlank { composed.badges.joinToString(" ") { it.label } },
                        mentionedFiles = draft.mentionedFiles,
                        stagedAttachments = draft.stagedAttachments,
                        inlineMentions = draft.inlineMentions,
                        includeGitDiff = draft.includeGitDiff,
                        includeStagedDiff = draft.includeStagedDiff,
                        includeTerminal = draft.includeTerminal,
                        activeSlashCommand = draft.activeSlashCommand,
                        quotedSnippets = draft.quotedSnippets,
                        commandInvocation = commandInvocation,
                    )
                    if (useServerQueue) {
                        core?.enqueuePrompt(
                            hostId = hostId,
                            agentId = sourceAgentId,
                            prompt = composed.wirePrompt,
                            displayPrompt = composed.displayPrompt,
                            badges = composed.badges,
                            queueId = queueItem.id,
                            commandInvocation = commandInvocation,
                        )
                        reloadHostDetailIfSelected(hostId)
                        reloadStageInternal(hostId, sourceAgentId)
                    } else {
                        val key = agentQueueKey(hostId, sourceAgentId)
                        runningAgentKeys.add(key)
                        _state.update { prev ->
                            val updatedList = prev.queuedPromptsByAgent[key].orEmpty() + queueItem
                            prev.copy(
                                queuedPromptsByAgent = prev.queuedPromptsByAgent + (key to updatedList),
                                toastMessage = "Queued next prompt",
                            )
                        }
                    }
                } else {
                    val qKey = agentQueueKey(hostId, sourceAgentId)
                    runningAgentKeys.add(qKey)
                    try {
                        val activeCore = core ?: throw IllegalStateException("Orbit core is not ready")
                        if (composed.effectiveDirective == FfiSlashDirective.GOAL && !supportsV2) {
                            val goalObjective = composed.displayPrompt.trim()
                            if (goalObjective.isNotEmpty()) {
                                runCatching {
                                    activeCore.startGoal(
                                        StartGoalRunRequest(
                                            hostId = hostId,
                                            agentId = sourceAgentId,
                                            objective = goalObjective,
                                            criteria = emptyList(),
                                            verifyCommand = null,
                                            maxIterations = null,
                                            maxDurationSecs = null,
                                            replaceExisting = false,
                                            dispatchInitialPrompt = false,
                                        )
                                    )
                                }
                                reloadHostDetailIfSelected(hostId)
                            }
                        }
                        activeCore.sendPromptRequest(
                            FfiSendPromptRequest(
                                hostId = hostId,
                                agentId = sourceAgentId,
                                prompt = composed.wirePrompt,
                                displayPrompt = composed.displayPrompt,
                                badges = composed.badges,
                                commandInvocation = commandInvocation,
                            )
                        )
                    } catch (sendErr: Throwable) {
                        runningAgentKeys.remove(qKey)
                        throw sendErr
                    }
                    reloadStageInternal(hostId, sourceAgentId)
                }
            } catch (t: Throwable) {
                _state.update { it.copy(lastError = extractErrorMessage(t, "Failed to send prompt")) }
            } finally {
                isDispatchingPrompt.set(false)
            }
        }
    }

    private fun handleLocalResolvedSlashPlan(
        hostId: String,
        sourceAgentId: String?,
        isNewSession: Boolean,
        draft: ComposerDraftState,
        cur: OrbitUiState,
        resolvedPlan: FfiResolvedSlashPlan,
    ): Boolean {
        if (resolvedPlan.kind == "send_prompt" || resolvedPlan.kind == "not_slash") {
            return false
        }
        when (resolvedPlan.kind) {
            "error" -> {
                postToast(resolvedPlan.errorMessage ?: "Invalid slash command")
                return true
            }
            "set_mode" -> {
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                val targetMode = resolvedPlan.targetMode
                if (targetMode != null) {
                    selectSessionMode(targetMode)
                } else {
                    requestSheet("settings")
                }
                return true
            }
            "set_model" -> {
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                val targetModel = resolvedPlan.targetModel?.trim()?.takeIf { it.isNotEmpty() }
                if (targetModel != null) {
                    val provider = cur.activeAgent?.provider ?: draft.provider
                    selectProviderModelAndEffort(provider, targetModel, cur.composer.effort)
                    postToast("Model: $targetModel")
                } else {
                    requestSheet("settings")
                }
                return true
            }
            "set_effort" -> {
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                val targetEffort = resolvedPlan.targetEffort
                if (targetEffort != null) {
                    selectEffort(targetEffort)
                    postToast("Effort: ${formatEffortLabel(targetEffort)}")
                } else {
                    requestSheet("settings")
                }
                return true
            }
            "set_fast_mode" -> {
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                when (resolvedPlan.fastModeEnabled) {
                    true -> setFastMode(true)
                    false -> setFastMode(false)
                    null -> toggleFastMode()
                }
                return true
            }
            "ask_btw" -> {
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                requestSheet("btw")
                resolvedPlan.argumentText.trim().takeIf { it.isNotEmpty() }?.let { submitSideQuestion(it) }
                return true
            }
            "fork" -> {
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                forkActiveAgent(
                    worktree = resolvedPlan.forkWorktree,
                    branch = resolvedPlan.forkBranch,
                    title = null,
                    initialPrompt = resolvedPlan.followUpPrompt,
                )
                return true
            }
            "compact" -> {
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                submitSlashCompact(resolvedPlan.focus.orEmpty(), resolvedPlan.followUpPrompt)
                return true
            }
            "rewind" -> {
                val aid = sourceAgentId ?: run {
                    postToast("Start an active session first to rewind")
                    return true
                }
                val turns = cur.agentStage?.turns ?: runCatching { core?.agentStage(hostId, aid)?.turns }.getOrNull().orEmpty()
                if (turns.isEmpty()) {
                    postToast("No completed turns available to rewind")
                    return true
                }
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                val steps = (resolvedPlan.rewindSteps?.toInt() ?: 1).coerceIn(1, turns.size)
                val anchor = turns[(turns.size - steps).coerceAtLeast(0)].anchorSeq
                runCatching {
                    core?.rewindAgentRequest(
                        FfiRewindAgentRequest(
                            hostId = hostId,
                            agentId = aid,
                            toBeforeSeq = anchor,
                            restoreFiles = true,
                            restorePaths = null,
                        )
                    )
                }
                reloadHostDetailIfSelected(hostId)
                reloadStageInternal(hostId, aid)
                postToast("Rewound $steps turn(s)")
                return true
            }
            "new_session" -> {
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = true)
                startNewSession()
                return true
            }
            "loop_action" -> {
                val aid = sourceAgentId ?: run {
                    postToast("Start an active session first to schedule /loop")
                    return true
                }
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                val sub = resolvedPlan.subaction ?: "create"
                if (sub == "create" && !resolvedPlan.cronExpr.isNullOrBlank() && !resolvedPlan.loopPrompt.isNullOrBlank()) {
                    val label = resolvedPlan.intervalLabel ?: resolvedPlan.cronExpr!!
                    core?.createAgentHeartbeatSchedule(
                        hostId = hostId,
                        agentId = aid,
                        name = "Loop ($label)",
                        cronExpr = resolvedPlan.cronExpr!!,
                        prompt = resolvedPlan.loopPrompt!!,
                        maxRuns = resolvedPlan.maxRuns,
                    )
                    reloadHostDetailIfSelected(hostId)
                    postToast("Started recurring loop ($label)")
                } else if (sub == "list") {
                    requestSheet("automations")
                } else {
                    val loops = cur.hostDetail?.schedules.orEmpty().filter { it.targetAgentId == aid }
                    loops.forEach { sc ->
                        when (sub) {
                            "pause" -> core?.pauseSchedule(hostId, sc.scheduleId)
                            "resume" -> core?.resumeSchedule(hostId, sc.scheduleId)
                            "stop" -> core?.deleteSchedule(hostId, sc.scheduleId)
                        }
                    }
                    reloadHostDetailIfSelected(hostId)
                    postToast(if (loops.isEmpty()) "No active loop on this session" else "Updated session loop")
                }
                return true
            }
            "monitor_action" -> {
                val aid = sourceAgentId ?: run {
                    postToast("Start an active session first to arm /monitor")
                    return true
                }
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                val sub = resolvedPlan.subaction ?: "create"
                if (sub == "create" && resolvedPlan.durationSecs != null && !resolvedPlan.monitorNote.isNullOrBlank()) {
                    runCatching {
                        core?.createTimer(
                            hostId = hostId,
                            agentId = aid,
                            durationSeconds = resolvedPlan.durationSecs!!,
                            prompt = resolvedPlan.monitorNote!!,
                            condition = TimerCondition.Never,
                        )
                    }
                    reloadHostDetailIfSelected(hostId)
                    postToast("Armed session monitor")
                } else {
                    val timers = runCatching { core?.listConditionalTimers(hostId, aid, false) }.getOrNull().orEmpty()
                    timers.forEach { tm -> runCatching { core?.cancelConditionalTimer(hostId, tm.timerId) } }
                    reloadHostDetailIfSelected(hostId)
                    postToast(if (timers.isEmpty()) "No armed monitor on this session" else "Canceled session monitor")
                }
                return true
            }
            "copy_last_reply" -> {
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                val replyText = cur.agentStage?.turns
                    ?.asReversed()
                    ?.firstNotNullOfOrNull { turn ->
                        val term = (turn.terminalReply as? FfiTimelineItem.AssistantMessage)?.text?.trim()
                        val last = (turn.lastAssistantReply as? FfiTimelineItem.AssistantMessage)?.text?.trim()
                        term?.takeIf { it.isNotEmpty() } ?: last?.takeIf { it.isNotEmpty() }
                    }
                if (!replyText.isNullOrEmpty()) {
                    copyTextToClipboard(replyText, "Copied last reply")
                } else {
                    postToast("No assistant reply available to copy")
                }
                return true
            }
            "open_panel" -> {
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                when (resolvedPlan.panel) {
                    "diff" -> toggleDiffInspector()
                    "terminal" -> requestSheet("terminal")
                    "schedule", "arena" -> requestSheet("automations")
                    else -> requestSheet("settings")
                }
                return true
            }
            "open_goal_panel" -> {
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                val activeGoal = cur.hostDetail?.goalRuns.orEmpty().firstOrNull {
                    it.agentId == sourceAgentId &&
                        (it.status == FfiGoalStatus.RUNNING || it.status == FfiGoalStatus.PAUSED || it.status == FfiGoalStatus.VERIFYING)
                }
                if (activeGoal != null) {
                    when (resolvedPlan.subaction) {
                        "stop" -> runCatching { core?.controlGoalRun(hostId, activeGoal.goalId, FfiGoalControlAction.CANCEL) }
                        "pause" -> runCatching { core?.controlGoalRun(hostId, activeGoal.goalId, FfiGoalControlAction.PAUSE) }
                        "resume" -> runCatching { core?.controlGoalRun(hostId, activeGoal.goalId, FfiGoalControlAction.RESUME) }
                        else -> requestSheet("automations")
                    }
                    reloadHostDetailIfSelected(hostId)
                } else {
                    postToast("No active goal on this session")
                }
                return true
            }
            else -> {
                clearDraftForScope(hostId, sourceAgentId, isNewSession, draft, clearAttachments = false)
                return true
            }
        }
    }

    fun interruptActiveAgent() {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val agentId = cur.selectedAgentId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.interruptAgent(hostId, agentId) }
            reloadStageInternal(hostId, agentId)
            reloadHostDetailIfSelected(hostId)
        }
    }

    fun resolvePermission(requestId: String, decision: String) {
        if (requestId.startsWith("demo_")) {
            _state.update { prev ->
                prev.copy(
                    demoPermissions = prev.demoPermissions.filterNot {
                        (it as? FfiTimelineItem.PermissionRequest)?.requestId == requestId
                    },
                    toastMessage = "Resolved approval ($decision)",
                )
            }
            return
        }
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val agentId = cur.selectedAgentId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.resolvePermission(hostId, agentId, requestId, decision) }
            reloadStageInternal(hostId, agentId)
        }
    }

    fun answerQuestion(requestId: String, answers: List<List<String>>) {
        if (requestId.startsWith("demo_")) {
            _state.update { prev ->
                prev.copy(
                    demoQuestions = prev.demoQuestions.filterNot {
                        (it as? FfiTimelineItem.QuestionRequest)?.requestId == requestId
                    },
                    toastMessage = "Submitted decision response",
                )
            }
            return
        }
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val agentId = cur.selectedAgentId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.answerQuestion(hostId, agentId, requestId, answers) }
            reloadStageInternal(hostId, agentId)
        }
    }

    fun interruptAgent(hostId: String, agentId: String) {
        val cleanHost = hostId.trim()
        val cleanAgent = agentId.trim()
        if (cleanHost.isEmpty() || cleanAgent.isEmpty()) return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.interruptAgent(cleanHost, cleanAgent) }
            reloadHostDetailIfSelected(cleanHost)
            if (_state.value.selectedHostId == cleanHost && _state.value.selectedAgentId == cleanAgent) {
                reloadStageInternal(cleanHost, cleanAgent)
            }
            _timelineChangeEvents.tryEmit(cleanHost to cleanAgent)
        }
    }

    fun answerQuestionForHost(
        hostId: String,
        agentId: String,
        requestId: String,
        answers: List<List<String>>,
    ) {
        val cleanHost = hostId.trim()
        val cleanAgent = agentId.trim()
        if (cleanHost.isEmpty() || cleanAgent.isEmpty()) return
        viewModelScope.launch(Dispatchers.IO) {
            try {
                core?.answerQuestion(cleanHost, cleanAgent, requestId, answers)
                reloadHostDetailIfSelected(cleanHost)
                if (_state.value.selectedHostId == cleanHost && _state.value.selectedAgentId == cleanAgent) {
                    reloadStageInternal(cleanHost, cleanAgent)
                }
                _timelineChangeEvents.tryEmit(cleanHost to cleanAgent)
                refreshOverviewPendingDecisions()
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to submit answer"))
            }
        }
    }

    private val stepDescriptorCache = LruCache<String, FfiToolStepDescriptor>(256)

    suspend fun describeStep(item: FfiTimelineItem, cwdOverride: String? = null): FfiToolStepDescriptor? {
        if (item is FfiTimelineItem.ToolCall && item.stepDescriptor != null) {
            return item.stepDescriptor
        }
        val cwd = cwdOverride ?: _state.value.activeCwd
        val cacheKey = if (item is FfiTimelineItem.ToolCall) {
            "$cwd::${item.callId}::${item.seq}::${item.status.name}"
        } else {
            null
        }
        if (cacheKey != null) {
            stepDescriptorCache.get(cacheKey)?.let { return it }
        }
        val described = withContext(Dispatchers.IO) {
            runCatching { core?.describeToolItem(item, cwd) }.getOrNull()
        }
        if (cacheKey != null && described != null) {
            stepDescriptorCache.put(cacheKey, described)
        }
        return described
    }

    // --- Git Diff Inspector ---

    fun loadGitReview(
        cwd: String = _state.value.activeCwd,
        staged: Boolean = _state.value.gitStagedMode,
        path: String? = _state.value.gitSelectedPath,
    ) {
        val hostId = _state.value.selectedHostId ?: return
        _state.update { it.copy(gitStagedMode = staged, gitSelectedPath = path) }
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.fetchGitStatus(hostId, cwd) }
            runCatching { core?.fetchGitDiff(hostId, cwd, null, staged) }
            val review = runCatching { core?.gitReview(hostId, cwd, null) }.getOrNull()
            if (review != null) {
                _state.update { if (it.selectedHostId == hostId && it.activeCwd == cwd) it.copy(gitReview = review) else it }
            }
        }
    }

    fun refreshGitDiff() {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        if (cur.isRefreshingGitDiff) return
        _state.update { it.copy(isRefreshingGitDiff = true) }
        viewModelScope.launch(Dispatchers.IO) {
            val startedAt = SystemClock.elapsedRealtime()
            try {
                reloadFleetInternal()
                val hostState = resolveHostConnectionState(hostId)
                val cwd = _state.value.activeCwd
                val staged = _state.value.gitStagedMode
                if (HostRefreshPolicy.shouldConnectOnRefresh(hostState)) {
                    runCatching { core?.connectHost(hostId) }
                } else if (HostRefreshPolicy.isOnline(hostState)) {
                    runCatching { core?.fetchGitStatus(hostId, cwd) }
                    runCatching { core?.fetchGitDiff(hostId, cwd, null, staged) }
                    runCatching { core?.fetchWorkspaceFiles(hostId, cwd) }
                }
                val elapsed = SystemClock.elapsedRealtime() - startedAt
                if (elapsed < 350L) {
                    delay(350L - elapsed)
                }
                val review = runCatching { core?.gitReview(hostId, cwd, null) }.getOrNull()
                val files = runCatching { core?.workspaceFiles(hostId, cwd) }.getOrNull()
                _state.update { prev ->
                    prev.copy(
                        gitReview = review ?: prev.gitReview,
                        workspaceFiles = files ?: prev.workspaceFiles,
                    )
                }
            } finally {
                _state.update { it.copy(isRefreshingGitDiff = false) }
            }
        }
    }

    fun setGitStagedMode(staged: Boolean) {
        loadGitReview(staged = staged)
    }

    fun selectGitFileFilter(path: String?) {
        loadGitReview(path = path)
    }

    fun toggleDiffInspector() {
        val opening = !_state.value.isDiffInspectorOpen
        _state.update { it.copy(isDiffInspectorOpen = opening) }
        if (opening) {
            loadGitReview()
        }
    }

    fun openDiffInspector(path: String? = null) {
        _state.update { it.copy(isDiffInspectorOpen = true, gitSelectedPath = path) }
        loadGitReview(path = path)
    }

    fun closeDiffInspector() {
        _state.update { it.copy(isDiffInspectorOpen = false) }
    }

    // --- Interactive PTY Terminal ---

    fun ensureTerminalStarted(cwd: String = _state.value.activeCwd) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            val detail = runCatching { core?.hostDetail(hostId) }.getOrNull()
            if (detail != null && detail.terminals.isNotEmpty()) {
                val targetId = detail.activeTerminalId ?: detail.terminals.first().terminalId
                runCatching { core?.attachTerminal(hostId, targetId, 1u) }
            } else {
                runCatching { core?.startTerminal(hostId, cwd.ifBlank { "~" }, cur.terminalCols, cur.terminalRows) }
            }
            val scr = runCatching { core?.terminalScreen(hostId) }.getOrNull()
            _state.update { it.copy(terminalScreen = scr) }
        }
    }

    fun spawnNewTerminal(cwd: String = _state.value.activeCwd) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.startTerminal(hostId, cwd.ifBlank { "~" }, cur.terminalCols, cur.terminalRows) }
            reloadHostDetailInternal(hostId)
            val scr = runCatching { core?.terminalScreen(hostId) }.getOrNull()
            _state.update { it.copy(terminalScreen = scr) }
        }
    }

    fun attachTerminalSession(terminalId: String, slot: UByte = 1u) {
        val hostId = _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.attachTerminal(hostId, terminalId, slot) }
            reloadHostDetailInternal(hostId)
            val scr = runCatching { core?.terminalScreen(hostId) }.getOrNull()
            _state.update { it.copy(terminalScreen = scr) }
        }
    }

    fun killTerminalSession(terminalId: String) {
        val hostId = _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.killTerminal(hostId, terminalId) }
            reloadHostDetailInternal(hostId)
            val scr = runCatching { core?.terminalScreen(hostId) }.getOrNull()
            _state.update { it.copy(terminalScreen = scr) }
        }
    }

    fun onTerminalViewportMeasured(cols: Int, rows: Int) {
        val clampedCols = cols.coerceIn(24, 240).toUShort()
        val clampedRows = rows.coerceIn(6, 120).toUShort()
        val cur = _state.value
        if (cur.terminalCols == clampedCols && cur.terminalRows == clampedRows) return
        _state.update { it.copy(terminalCols = clampedCols, terminalRows = clampedRows) }
        val hostId = cur.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.resizeTerminal(hostId, clampedCols, clampedRows) }
            val scr = runCatching { core?.terminalScreen(hostId) }.getOrNull()
            if (scr != null) {
                _state.update { it.copy(terminalScreen = scr) }
            }
        }
    }

    fun sendTerminalKeys(keys: String) {
        val hostId = _state.value.selectedHostId ?: return
        if (keys.isEmpty()) return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.sendTerminalKeys(hostId, keys) }
        }
    }

    fun sendTerminalBytes(bytes: ByteArray) {
        val current = _state.value
        val hostId = current.selectedHostId ?: return
        val slot: UByte = current.hostDetail?.takeIf { it.host.hostId == hostId }?.activeTerminalSlot?.coerceAtLeast(1u) ?: 1u
        if (bytes.isEmpty()) return
        if (terminalInput.trySend(Triple(hostId, slot, bytes)).isFailure) {
            postToast(getApplication<Application>().getString(dev.orbit.android.R.string.terminal_busy))
        }
    }

    private fun resetContextOccupancyTracking(clearObservedScope: Boolean = false) {
        contextOccupancyGeneration.incrementAndGet()
        lastContextOccupancyFetchMs = 0L
        lastContextOccupancyScopeKey = null
        inFlightContextOccupancyScopeKey = null
        if (clearObservedScope) {
            lastObservedOccupancyScopeKey = null
        }
        syncContextOccupancyPolling()
    }

    internal fun invalidateContextOccupancy(
        hostId: String? = null,
        agentId: String? = null,
        clearCached: Boolean = true,
    ) {
        val cur = _state.value
        val matchesHost = hostId == null || cur.selectedHostId == hostId
        val matchesAgent = agentId == null || cur.selectedAgentId == agentId
        if (!matchesHost || !matchesAgent) return
        resetContextOccupancyTracking(clearObservedScope = false)
        if (clearCached && cur.contextOccupancy != null) {
            _state.update { prev ->
                val prevHostOk = hostId == null || prev.selectedHostId == hostId
                val prevAgentOk = agentId == null || prev.selectedAgentId == agentId
                if (prevHostOk && prevAgentOk && prev.contextOccupancy != null) {
                    prev.copy(contextOccupancy = null)
                } else {
                    prev
                }
            }
        }
    }

    /**
     * Parity-6 contract: ZERO background polling timers for context occupancy.
     * Unconditionally cancels and clears any legacy polling job reference.
     */
    private fun syncContextOccupancyPolling() {
        contextOccupancyPollJob?.cancel()
        contextOccupancyPollJob = null
    }

    /**
     * Parity-6 contract: context occupancy is fetched strictly ON-DEMAND (when opening the `•••`
     * menu, opening `ContextOccupancyDetailSheet`, or tapping Refresh/Compact). This hook never
     * initiates RPCs on timeline/host deltas; it only clears stale occupancy across scope switches.
     */
    private fun observeContextOccupancySignals() {
        syncContextOccupancyPolling()
        val cur = _state.value
        val hostId = cur.selectedHostId
        val agentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode && !it.startsWith("opt_") }
        val nextScope = if (hostId == null || agentId == null || cur.isActiveAgentPersonalAgent) {
            null
        } else {
            "$hostId::$agentId"
        }
        if (nextScope == lastObservedOccupancyScopeKey) return
        lastObservedOccupancyScopeKey = nextScope
        resetContextOccupancyTracking(clearObservedScope = false)
        if (cur.contextOccupancy != null && (nextScope == null || cur.contextOccupancy.agentId != agentId)) {
            _state.update { prev ->
                val prevAgent = prev.selectedAgentId?.takeIf { !prev.isNewSessionMode && !it.startsWith("opt_") }
                val prevScope = if (prev.selectedHostId == null || prevAgent == null || prev.isActiveAgentPersonalAgent) {
                    null
                } else {
                    "${prev.selectedHostId}::$prevAgent"
                }
                if (prevScope == nextScope && prev.contextOccupancy != null && (nextScope == null || prev.contextOccupancy.agentId != agentId)) {
                    prev.copy(contextOccupancy = null)
                } else {
                    prev
                }
            }
        }
    }

    /**
     * On-demand context occupancy fetch guarded by `(hostId, agentId, generation)` staleness checks
     * and in-flight request deduplication.
     */
    fun refreshContextOccupancy(force: Boolean = false) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val agentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode } ?: return
        if (agentId.startsWith("opt_") || cur.isActiveAgentPersonalAgent) return
        val scopeKey = "$hostId::$agentId"
        val nowMs = SystemClock.elapsedRealtime()
        if (!force &&
            lastContextOccupancyScopeKey == scopeKey &&
            (nowMs - lastContextOccupancyFetchMs) < 4_000L &&
            cur.contextOccupancy?.agentId == agentId
        ) {
            return
        }
        if (!force && inFlightContextOccupancyScopeKey == scopeKey) {
            return
        }
        inFlightContextOccupancyScopeKey = scopeKey
        val gen = contextOccupancyGeneration.incrementAndGet()
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = core ?: coreReady.await() ?: return@launch
                if (contextOccupancyGeneration.get() != gen) return@launch
                val breakdown = runCatching {
                    activeCore.getContextOccupancy(hostId, agentId)
                }.getOrNull() ?: return@launch
                if (contextOccupancyGeneration.get() != gen) return@launch
                if (breakdown.agentId != agentId) return@launch
                lastContextOccupancyScopeKey = scopeKey
                lastContextOccupancyFetchMs = SystemClock.elapsedRealtime()
                _state.update { prev ->
                    if (prev.selectedHostId != hostId || prev.isNewSessionMode || prev.selectedAgentId != agentId) {
                        prev
                    } else {
                        prev.copy(contextOccupancy = breakdown)
                    }
                }
            } finally {
                if (contextOccupancyGeneration.get() == gen) {
                    inFlightContextOccupancyScopeKey = null
                }
            }
        }
    }

    fun setUsageInsightsDays(days: UInt) {
        val normalized = if (days <= 7u) 7u else 30u
        _state.update { it.copy(usageInsightsDays = normalized) }
        refreshUsageInsights(normalized)
    }

    fun refreshUsageInsights(daysOverride: UInt? = null) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val days = daysOverride ?: cur.usageInsightsDays
        val gen = usageInsightsGeneration.incrementAndGet()
        viewModelScope.launch(Dispatchers.IO) {
            refreshUsageInsightsInternal(hostId, days, gen)
        }
    }

    private fun refreshUsageInsightsInternal(
        hostId: String,
        days: UInt,
        gen: Long = usageInsightsGeneration.incrementAndGet(),
    ) {
        val activeCore = core ?: return
        val snapshot = runCatching { activeCore.getUsageInsights(hostId, days) }.getOrNull() ?: return
        if (usageInsightsGeneration.get() != gen) return
        _state.update { prev ->
            if (prev.selectedHostId != hostId || prev.usageInsightsDays != days) {
                prev
            } else {
                prev.copy(usageInsights = snapshot)
            }
        }
    }

    fun refreshQuotasAndModels(forceModels: Boolean = false) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val days = cur.usageInsightsDays
        val usageGen = usageInsightsGeneration.incrementAndGet()
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.refreshQuotas(hostId) }
            runCatching { core?.refreshProviderModels(hostId, forceModels) }
            refreshUsageInsightsInternal(hostId, days, usageGen)
            reloadHostDetailIfSelected(hostId)
        }
    }

    private val diagramCache = LruCache<String, FfiRenderDiagramView>(96)

    suspend fun renderDiagram(
        kind: FfiDiagramKind,
        source: String,
        isDark: Boolean,
    ): FfiRenderDiagramView? {
        val cacheKey = "${kind.name}::${if (isDark) "dark" else "light"}::$source"
        diagramCache.get(cacheKey)?.let { return it }
        val activeCore = core ?: coreReady.await() ?: return null
        val theme = if (isDark) FfiDiagramTheme.DARK else FfiDiagramTheme.LIGHT
        val rendered = withContext(Dispatchers.Default) {
            runCatching {
                activeCore.renderDiagram(
                    FfiRenderDiagramRequest(
                        kind = kind,
                        source = source,
                        theme = theme,
                    )
                )
            }.getOrNull()
        } ?: return null
        diagramCache.put(cacheKey, rendered)
        return rendered
    }

    // --- Automations (Schedules, Timers, Goals, Monitors, Workflows) ---

    fun refreshAutomations(hostId: String? = null) {
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.refreshHost(targetHostId) }
            runCatching { core?.listConditionalTimers(targetHostId, null, true) }
            runCatching { core?.listGoalRuns(targetHostId, null) }
            runCatching { core?.listMonitorWatches(targetHostId, null) }
            runCatching { core?.listWorkflowRuns(targetHostId, true) }
            reloadHostDetailIfSelected(targetHostId)
        }
        if (targetHostId == _state.value.selectedHostId) {
            refreshPermissionRulesAndGuardian()
        }
    }

    fun createSchedule(
        name: String,
        cronExpr: String,
        prompt: String,
        cwd: String,
        provider: FfiProviderKind,
        mode: FfiSessionMode,
        worktree: Boolean,
        archiveOnFinish: Boolean,
        hostId: String? = null,
    ) {
        val cur = _state.value
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: cur.selectedHostId ?: return
        val workspaceId = if (targetHostId == cur.selectedHostId) cur.activeWorkspaceId else null
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.createSchedule(
                    FfiCreateScheduleRequest(
                        hostId = targetHostId,
                        name = name,
                        cronExpr = cronExpr,
                        timezone = null,
                        prompt = prompt,
                        cwd = cwd.ifBlank { "~" },
                        workspaceId = workspaceId,
                        provider = provider,
                        acpAgentId = null,
                        model = cur.composer.model,
                        effort = cur.composer.effort,
                        fastMode = cur.composer.fastMode,
                        mode = mode,
                        worktree = worktree,
                        archiveOnFinish = archiveOnFinish,
                        maxRuns = null,
                    )
                )
            }.onSuccess {
                postToast("Created automation \"$name\"")
                reloadHostDetailIfSelected(targetHostId)
            }.onFailure { t ->
                postToast(extractErrorMessage(t, "Failed to create automation"))
            }
        }
    }

    fun pauseSchedule(scheduleId: String, hostId: String? = null) {
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.pauseSchedule(targetHostId, scheduleId)
            }.onSuccess {
                reloadHostDetailIfSelected(targetHostId)
            }.onFailure { t ->
                postToast(extractErrorMessage(t, "Failed to pause automation"))
            }
        }
    }

    fun resumeSchedule(scheduleId: String, hostId: String? = null) {
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.resumeSchedule(targetHostId, scheduleId)
            }.onSuccess {
                reloadHostDetailIfSelected(targetHostId)
            }.onFailure { t ->
                postToast(extractErrorMessage(t, "Failed to resume automation"))
            }
        }
    }

    fun runScheduleOnce(scheduleId: String, hostId: String? = null) {
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.runScheduleOnce(targetHostId, scheduleId)
            }.onSuccess {
                postToast("Triggered automation run")
                reloadHostDetailIfSelected(targetHostId)
            }.onFailure { t ->
                postToast(extractErrorMessage(t, "Failed to trigger automation"))
            }
        }
    }

    fun deleteSchedule(scheduleId: String, hostId: String? = null) {
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.deleteSchedule(targetHostId, scheduleId)
            }.onSuccess {
                postToast("Deleted automation")
                reloadHostDetailIfSelected(targetHostId)
            }.onFailure { t ->
                postToast(extractErrorMessage(t, "Failed to delete automation"))
            }
        }
    }

    fun fetchScheduleRuns(scheduleId: String, hostId: String? = null) {
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.fetchScheduleRuns(targetHostId, scheduleId, 16u) }
                .onFailure { t -> postToast(extractErrorMessage(t, "Failed to fetch run history")) }
            delay(250)
            val runs = runCatching { core?.scheduleRuns(targetHostId, scheduleId) }.getOrNull().orEmpty()
            val cacheKey = scheduleRunsCacheKey(targetHostId, scheduleId)
            _state.update { prev ->
                if (prev.hosts.none { it.hostId == targetHostId }) {
                    prev
                } else {
                    prev.copy(scheduleRunsById = prev.scheduleRunsById + (cacheKey to runs))
                }
            }
        }
    }

    fun cancelConditionalTimer(timerId: String, hostId: String? = null) {
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.cancelConditionalTimer(targetHostId, timerId)
                postToast("Timer canceled")
                reloadHostDetailIfSelected(targetHostId)
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to cancel timer"))
            }
        }
    }

    fun fireConditionalTimerNow(timerId: String, hostId: String? = null) {
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.fireConditionalTimerNow(targetHostId, timerId)
                postToast("Timer fired")
                reloadHostDetailIfSelected(targetHostId)
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to fire timer"))
            }
        }
    }

    fun controlGoalRun(goalId: String, action: FfiGoalControlAction, hostId: String? = null) {
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.controlGoalRun(targetHostId, goalId, action)
                val label = when (action) {
                    FfiGoalControlAction.PAUSE -> "Goal paused"
                    FfiGoalControlAction.RESUME -> "Goal resumed"
                    FfiGoalControlAction.CANCEL -> "Goal stopped"
                    FfiGoalControlAction.VERIFY_NOW -> "Verification triggered"
                }
                postToast(label)
                reloadHostDetailIfSelected(targetHostId)
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to update goal"))
            }
        }
    }

    fun stopMonitorWatch(monitorId: String, hostId: String? = null) {
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.stopMonitorWatch(targetHostId, monitorId)
                postToast("Monitor stopped")
                reloadHostDetailIfSelected(targetHostId)
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to stop monitor"))
            }
        }
    }

    fun cancelWorkflowRun(runId: String, hostId: String? = null) {
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.cancelWorkflowRun(targetHostId, runId)
                postToast("Workflow canceled")
                reloadHostDetailIfSelected(targetHostId)
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to cancel workflow"))
            }
        }
    }

    // --- Workspace Shared Board & Sibling Peers ---

    fun fetchWorkspaceBoardAndEvents(workspaceId: String) {
        val hostId = _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.fetchWorkspaceBoard(hostId, workspaceId) }
            runCatching { core?.fetchWorkspaceEvents(hostId, workspaceId, 40u) }
            delay(200)
            reloadHostDetailIfSelected(hostId)
        }
    }

    fun updateWorkspaceGoal(workspaceId: String, goal: String) {
        val hostId = _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.updateWorkspaceGoal(hostId, workspaceId, goal)
            }.onSuccess {
                postToast("Mission goal updated")
                reloadHostDetailIfSelected(hostId)
            }.onFailure { t ->
                postToast(extractErrorMessage(t, "Failed to update mission goal"))
            }
        }
    }

    fun updateWorkspaceBoard(workspaceId: String, content: String) {
        val hostId = _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.updateWorkspaceBoard(hostId, workspaceId, content, null, "android")
            }.onSuccess {
                postToast("Board saved")
                reloadHostDetailIfSelected(hostId)
            }.onFailure { t ->
                postToast(extractErrorMessage(t, "Failed to save board"))
            }
        }
    }

    fun resolveWorkspaceConflict(
        workspaceId: String,
        filePath: String? = null,
        resolution: String? = null,
    ) {
        val hostId = _state.value.selectedHostId ?: return
        val cleanFile = filePath?.trim()?.takeIf { it.isNotEmpty() }
        val cleanResolution = resolution?.trim()?.takeIf { it.isNotEmpty() }
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.resolveWorkspaceConflict(hostId, workspaceId, cleanFile, cleanResolution)
                runCatching { activeCore.fetchWorkspaceEvents(hostId, workspaceId, 60u) }
            }.onSuccess {
                postToast(getApplication<Application>().getString(R.string.w2_tools_board_conflict_resolved_toast))
                delay(150)
                reloadHostDetailIfSelected(hostId)
                refreshSidebarInternal()
            }.onFailure { t ->
                postToast(extractErrorMessage(t, "Failed to resolve conflict"))
            }
        }
    }

    fun spawnWorkspacePeer(
        workspaceId: String,
        handle: String,
        prompt: String,
        worktree: Boolean,
    ) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val wsCwd = cur.hostDetail?.workspaces?.firstOrNull { it.workspaceId == workspaceId }?.cwd
            ?: cur.activeCwd
        val inheritedPeerMode = if (cur.composer.mode == FfiSessionMode.Plan) {
            loadSavedDefaultPermissionMode(getApplication())
        } else {
            cur.composer.mode
        }
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.spawnWorkspacePeer(
                    FfiSpawnWorkspacePeerRequest(
                        hostId = hostId,
                        workspaceId = workspaceId,
                        cwd = wsCwd.ifBlank { "~" },
                        extraDirs = emptyList(),
                        provider = cur.composer.provider,
                        acpAgentId = null,
                        model = cur.composer.model,
                        effort = cur.composer.effort,
                        fastMode = cur.composer.fastMode,
                        mode = inheritedPeerMode,
                        initialPrompt = prompt,
                        worktreeBranch = if (worktree) "auto" else null,
                        handle = handle.trim().ifEmpty { null },
                        profileId = null,
                    )
                )
            }.onSuccess { spawnedId ->
                if (spawnedId.isNotBlank()) {
                    postToast("Spawned peer ${handle.ifBlank { "session" }}")
                    reloadHostDetailIfSelected(hostId)
                }
            }.onFailure { t ->
                postToast(extractErrorMessage(t, "Failed to spawn peer"))
            }
        }
    }

    // --- Side Question (`/btw`) ---

    private val cancelledSideQuestionEntryIds = java.util.Collections.synchronizedSet(mutableSetOf<String>())
    private val isPromotingSideQuestion = java.util.concurrent.atomic.AtomicBoolean(false)

    private fun wireEffortSlug(effort: FfiReasoningEffort): String = when (effort) {
        FfiReasoningEffort.OFF -> "off"
        FfiReasoningEffort.LOW -> "low"
        FfiReasoningEffort.MEDIUM -> "medium"
        FfiReasoningEffort.HIGH -> "high"
        FfiReasoningEffort.XHIGH -> "xhigh"
        FfiReasoningEffort.MAX -> "max"
        FfiReasoningEffort.ULTRA -> "ultra"
    }

    internal fun wireProviderSlug(provider: FfiProviderKind): String = when (provider) {
        FfiProviderKind.ANTIGRAVITY -> "antigravity"
        FfiProviderKind.CODEX -> "codex"
        FfiProviderKind.CLAUDE_CODE -> "claude_code"
        FfiProviderKind.OPEN_CODE -> "opencode"
        FfiProviderKind.GEMINI_CLI -> "gemini_cli"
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

    fun hydrateAndWarmSideQuestion() {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val scopeKey = cur.activeSideQuestionScopeKey
        val agentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode }
        val cwd = cur.activeCwd.ifBlank { "~" }
        val provider = cur.activeAgent?.provider ?: cur.composer.provider
        val acpAgentId = cur.activeAgent?.acpAgentId
        val model = cur.activeAgent?.model ?: cur.composer.model
        val effort = cur.activeAgent?.effort ?: cur.composer.effort
        val fastMode = cur.activeAgent?.fastMode ?: cur.composer.fastMode

        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val raw = core?.getSideQuestionThreadJson(hostId, agentId, cwd) ?: return@runCatching
                val obj = JSONObject(raw)
                val arr = obj.optJSONArray("entries") ?: return@runCatching
                val parsed = buildList {
                    for (i in 0 until arr.length()) {
                        val item = arr.optJSONObject(i) ?: continue
                        val eid = item.optString("entry_id")
                        val q = item.optString("question")
                        if (eid.isBlank()) continue
                        val status = item.optString("status", "done")
                        val stepsArr = item.optJSONArray("steps")
                        val steps = buildList {
                            if (stepsArr != null) {
                                for (j in 0 until stepsArr.length()) {
                                    val st = stepsArr.optJSONObject(j) ?: continue
                                    val sid = st.optString("step_id")
                                    val lbl = st.optString("label")
                                    if (sid.isNotBlank() && lbl.isNotBlank()) {
                                        add(SideQuestionStepItem(sid, lbl, st.optString("status", "completed")))
                                    }
                                }
                            }
                        }
                        val wbArr = item.optJSONArray("write_blocks")
                        val writeBlocks = buildList {
                            if (wbArr != null) {
                                for (j in 0 until wbArr.length()) {
                                    val wb = wbArr.optJSONObject(j) ?: continue
                                    val tn = wb.optString("tool_name")
                                    val r = wb.optString("reason")
                                    if (tn.isNotBlank()) add("$tn: $r")
                                }
                            }
                        }
                        add(
                            SideQuestionEntry(
                                id = eid,
                                question = q,
                                answer = item.optString("answer", ""),
                                isStreaming = status == "streaming",
                                isCancelled = status == "cancelled",
                                error = item.optString("error").takeIf { it.isNotBlank() },
                                steps = steps,
                                writeBlocks = writeBlocks,
                                strategy = item.optString("strategy").takeIf { it.isNotBlank() },
                            ),
                        )
                    }
                }
                _state.update { prev ->
                    val existingStreaming = prev.sideQuestionsByScope[scopeKey].orEmpty().filter { it.isStreaming }
                    val parsedIds = parsed.map { it.id }.toSet()
                    val merged = parsed + existingStreaming.filter { it.id !in parsedIds }
                    prev.copy(sideQuestionsByScope = prev.sideQuestionsByScope + (scopeKey to merged))
                }
            }

            runCatching {
                val warmReq = JSONObject().apply {
                    put("host_id", hostId)
                    if (agentId != null) put("agent_id", agentId)
                    put("cwd", cwd)
                    put("provider", wireProviderSlug(provider))
                    if (acpAgentId != null) put("acp_agent_id", acpAgentId)
                    if (model != null) put("model", model)
                    if (effort != null) put("effort", wireEffortSlug(effort))
                    put("fast_mode", fastMode)
                }
                core?.warmSideSessionJson(warmReq.toString())
            }
        }
    }

    fun cancelSideQuestion() {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val scopeKey = cur.activeSideQuestionScopeKey
        val streaming = cur.sideQuestionsByScope[scopeKey].orEmpty().filter { it.isStreaming }
        if (streaming.isEmpty()) return
        val toCancel = mutableListOf<String>()
        for (item in streaming) {
            cancelledSideQuestionEntryIds.add(item.id)
            if (item.requestId.isNotBlank()) {
                toCancel.add(item.requestId)
            }
        }
        _state.update { prev ->
            val list = prev.sideQuestionsByScope[scopeKey].orEmpty().map { item ->
                if (item.isStreaming) item.copy(isStreaming = false, isCancelled = true) else item
            }
            prev.copy(sideQuestionsByScope = prev.sideQuestionsByScope + (scopeKey to list))
        }
        viewModelScope.launch(Dispatchers.IO) {
            for (reqId in toCancel) {
                runCatching { core?.cancelSideQuestion(hostId, reqId) }
            }
        }
    }

    fun promoteSideQuestionToSession(worktree: Boolean = false) {
        if (!isPromotingSideQuestion.compareAndSet(false, true)) return
        val cur = _state.value
        val hostId = cur.selectedHostId ?: run {
            isPromotingSideQuestion.set(false)
            return
        }
        val agentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode }
        val cwd = cur.activeCwd.ifBlank { "~" }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                runCatching {
                    val payload = JSONObject().apply {
                        put("host_id", hostId)
                        if (agentId != null) put("agent_id", agentId)
                        put("cwd", cwd)
                        put(
                            "target",
                            JSONObject().put("kind", if (worktree) "new_worktree" else "same_directory"),
                        )
                    }
                    val raw = core?.promoteSideQuestionToSessionJson(payload.toString())
                        ?: throw IllegalStateException("Orbit core not ready")
                    val res = JSONObject(raw)
                    val newAgentId = res.optJSONObject("agent")?.optString("agent_id").orEmpty()
                    reloadHostDetailInternal(hostId)
                    if (newAgentId.isNotBlank()) {
                        selectAgent(newAgentId)
                    }
                    postToast(if (worktree) "Promoted in new Git worktree" else "Promoted to session")
                }.onFailure { err ->
                    postToast(extractErrorMessage(err, "Failed to promote side question"))
                }
            } finally {
                isPromotingSideQuestion.set(false)
            }
        }
    }

    fun setSideQuestionDraft(text: String) {
        val scopeKey = _state.value.activeSideQuestionScopeKey
        _state.update { prev ->
            prev.copy(sideQuestionDraftsByScope = prev.sideQuestionDraftsByScope + (scopeKey to text))
        }
    }

    fun clearSideQuestions() {
        val cur = _state.value
        val hostId = cur.selectedHostId
        val agentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode }
        val cwd = cur.activeCwd.ifBlank { "~" }
        val scopeKey = cur.activeSideQuestionScopeKey
        val streamingReqIds = cur.sideQuestionsByScope[scopeKey]
            .orEmpty()
            .filter { it.isStreaming && it.requestId.isNotBlank() }
            .map { it.requestId }
        _state.update { prev ->
            prev.copy(sideQuestionsByScope = prev.sideQuestionsByScope - scopeKey)
        }
        if (hostId != null) {
            viewModelScope.launch(Dispatchers.IO) {
                for (reqId in streamingReqIds) {
                    runCatching { core?.cancelSideQuestion(hostId, reqId) }
                }
                runCatching { core?.resetSideQuestionThread(hostId, agentId, cwd, true) }
            }
        }
    }

    fun promoteSideQuestionToComposer(entry: SideQuestionEntry) {
        val excerpt = buildString {
            appendLine("Side Q: ${entry.question}")
            append(entry.answer.trim())
        }
        addQuotedAssistantReply(excerpt)
    }

    fun submitSideQuestion(question: String) {
        val trimmed = question.trim()
        if (trimmed.isEmpty()) return
        val cur = _state.value
        val hostId = cur.selectedHostId ?: run {
            postToast("Select a host first to ask a side question")
            return
        }
        val scopeKey = cur.activeSideQuestionScopeKey
        val entryId = UUID.randomUUID().toString()
        val initialEntry = SideQuestionEntry(
            id = entryId,
            question = trimmed,
            answer = "",
            isStreaming = true,
        )
        _state.update { prev ->
            val list = prev.sideQuestionsByScope[scopeKey].orEmpty() + initialEntry
            prev.copy(sideQuestionsByScope = prev.sideQuestionsByScope + (scopeKey to list))
        }

        val agentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode }
        val cwd = cur.activeCwd.ifBlank { "~" }
        val provider = cur.activeAgent?.provider ?: cur.composer.provider
        val acpAgentId = cur.activeAgent?.acpAgentId
        val model = cur.activeAgent?.model ?: cur.composer.model
        val effort = cur.activeAgent?.effort ?: cur.composer.effort
        val fastMode = cur.activeAgent?.fastMode ?: cur.composer.fastMode

        viewModelScope.launch(Dispatchers.IO) {
            val sideListener = object : SideQuestionListener {
                override fun onSideQuestionEvent(event: FfiSideQuestionEvent) {
                    if (cancelledSideQuestionEntryIds.contains(entryId) && event !is FfiSideQuestionEvent.Done) {
                        return
                    }
                    when (event) {
                        is FfiSideQuestionEvent.Delta -> {
                            _state.update { prev ->
                                val list = prev.sideQuestionsByScope[scopeKey].orEmpty().map { item ->
                                    if (item.id == entryId && item.isStreaming && !item.isCancelled) {
                                        item.copy(answer = item.answer + event.textDelta)
                                    } else {
                                        item
                                    }
                                }
                                prev.copy(sideQuestionsByScope = prev.sideQuestionsByScope + (scopeKey to list))
                            }
                        }
                        is FfiSideQuestionEvent.Rich -> {
                            runCatching {
                                val obj = JSONObject(event.eventJson)
                                when (obj.optString("kind")) {
                                    "session_meta" -> {
                                        val strat = obj.optString("strategy").takeIf { it.isNotBlank() }
                                        if (strat != null) {
                                            _state.update { prev ->
                                                val list = prev.sideQuestionsByScope[scopeKey].orEmpty().map { item ->
                                                    if (item.id == entryId) item.copy(strategy = strat) else item
                                                }
                                                prev.copy(sideQuestionsByScope = prev.sideQuestionsByScope + (scopeKey to list))
                                            }
                                        }
                                    }
                                    "step_started", "step_updated" -> {
                                        val st = obj.optJSONObject("step") ?: return@runCatching
                                        val sid = st.optString("step_id")
                                        val lbl = st.optString("label")
                                        val status = st.optString("status", "running")
                                        if (sid.isNotBlank() && lbl.isNotBlank()) {
                                            _state.update { prev ->
                                                val list = prev.sideQuestionsByScope[scopeKey].orEmpty().map { item ->
                                                    if (item.id == entryId) {
                                                        val exists = item.steps.any { it.stepId == sid }
                                                        val nextSteps = if (exists) {
                                                            item.steps.map { s ->
                                                                if (s.stepId == sid) s.copy(label = lbl, status = status) else s
                                                            }
                                                        } else {
                                                            item.steps + SideQuestionStepItem(sid, lbl, status)
                                                        }
                                                        item.copy(steps = nextSteps)
                                                    } else {
                                                        item
                                                    }
                                                }
                                                prev.copy(sideQuestionsByScope = prev.sideQuestionsByScope + (scopeKey to list))
                                            }
                                        }
                                    }
                                    "write_blocked" -> {
                                        val notice = obj.optJSONObject("notice") ?: return@runCatching
                                        val tn = notice.optString("tool_name")
                                        val reason = notice.optString("reason")
                                        if (tn.isNotBlank()) {
                                            val text = "$tn: $reason"
                                            _state.update { prev ->
                                                val list = prev.sideQuestionsByScope[scopeKey].orEmpty().map { item ->
                                                    if (item.id == entryId && text !in item.writeBlocks) {
                                                        item.copy(writeBlocks = item.writeBlocks + text)
                                                    } else {
                                                        item
                                                    }
                                                }
                                                prev.copy(sideQuestionsByScope = prev.sideQuestionsByScope + (scopeKey to list))
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        is FfiSideQuestionEvent.Done -> {
                            cancelledSideQuestionEntryIds.remove(entryId)
                            _state.update { prev ->
                                val list = prev.sideQuestionsByScope[scopeKey].orEmpty().map { item ->
                                    if (item.id == entryId) {
                                        val isCancelled = event.cancelled || item.isCancelled
                                        item.copy(
                                            answer = event.fullText.ifBlank { item.answer },
                                            isStreaming = false,
                                            isCancelled = isCancelled,
                                            error = if (isCancelled) null else event.error?.takeIf { it.isNotBlank() },
                                        )
                                    } else {
                                        item
                                    }
                                }
                                prev.copy(sideQuestionsByScope = prev.sideQuestionsByScope + (scopeKey to list))
                            }
                        }
                    }
                }
            }

            try {
                val reqId = core?.askSideQuestion(
                    FfiAskSideQuestionRequest(
                        hostId = hostId,
                        agentId = agentId,
                        cwd = cwd,
                        provider = provider,
                        acpAgentId = acpAgentId,
                        model = model,
                        effort = effort,
                        fastMode = fastMode,
                        question = trimmed,
                        contextSummary = "",
                        forceFreshFork = false,
                        entryId = entryId,
                    ),
                    sideListener,
                )
                if (!reqId.isNullOrBlank()) {
                    if (cancelledSideQuestionEntryIds.remove(entryId)) {
                        runCatching { core?.cancelSideQuestion(hostId, reqId) }
                    } else {
                        _state.update { prev ->
                            val list = prev.sideQuestionsByScope[scopeKey].orEmpty().map { item ->
                                if (item.id == entryId) {
                                    item.copy(requestId = reqId)
                                } else {
                                    item
                                }
                            }
                            prev.copy(sideQuestionsByScope = prev.sideQuestionsByScope + (scopeKey to list))
                        }
                    }
                }
            } catch (t: Throwable) {
                val msg = extractErrorMessage(t, "Side question failed")
                _state.update { prev ->
                    val list = prev.sideQuestionsByScope[scopeKey].orEmpty().map { item ->
                        if (item.id == entryId) {
                            item.copy(isStreaming = false, error = msg)
                        } else {
                            item
                        }
                    }
                    prev.copy(sideQuestionsByScope = prev.sideQuestionsByScope + (scopeKey to list))
                }
            }
        }
    }

    // --- Archived Sessions ---

    fun unarchiveAgent(
        agentId: String,
        hostId: String? = null,
        openAfterRestore: Boolean = true,
    ) {
        val resolvedHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.unarchiveAgent(resolvedHostId, agentId)
            }.onSuccess {
                if (_state.value.selectedHostId == resolvedHostId) {
                    reloadHostDetailInternal(resolvedHostId)
                } else {
                    refreshCachedHostDetailInternal(resolvedHostId)
                }
                refreshSidebarInternal()
                if (openAfterRestore) {
                    selectHostAndAgent(resolvedHostId, agentId)
                }
                postToast("Session restored")
            }.onFailure { t ->
                postToast(extractErrorMessage(t, "Failed to restore session"))
            }
        }
    }

    fun deleteAgentPermanently(agentId: String, hostId: String? = null) {
        val resolvedHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: _state.value.selectedHostId ?: return
        val qKey = agentQueueKey(resolvedHostId, agentId)
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                activeCore.deleteAgent(resolvedHostId, agentId)
            }.onSuccess {
                runningAgentKeys.remove(qKey)
                notifiedApprovalAgentKeys.remove(qKey)
                drainingAgentKeys.remove(qKey)
                OrbitNotificationHelper.cancelAgentNotifications(getApplication(), resolvedHostId, agentId)
                val deletedScope = "$resolvedHostId::$agentId"
                composerDraftsByScope.remove(deletedScope)
                _state.update { prev ->
                    val cleanedQueues = prev.queuedPromptsByAgent - qKey
                    val cleanedExtras = prev.composerExtrasByScope - deletedScope
                    if (prev.selectedHostId == resolvedHostId && prev.selectedAgentId == agentId) {
                        resetContextOccupancyTracking(clearObservedScope = true)
                        prev.copy(
                            selectedAgentId = null,
                            isNewSessionMode = true,
                            agentStage = null,
                            contextOccupancy = null,
                            queuedPromptsByAgent = cleanedQueues,
                            composerExtrasByScope = cleanedExtras,
                        )
                    } else {
                        prev.copy(
                            queuedPromptsByAgent = cleanedQueues,
                            composerExtrasByScope = cleanedExtras,
                        )
                    }
                }
                if (_state.value.selectedHostId == resolvedHostId) {
                    reloadHostDetailInternal(resolvedHostId)
                } else {
                    refreshCachedHostDetailInternal(resolvedHostId)
                }
                refreshSidebarInternal()
                postToast("Session deleted")
            }.onFailure { t ->
                postToast(extractErrorMessage(t, "Failed to delete session"))
            }
        }
    }

    fun deleteArchivedAgentsBatch(targets: List<Pair<String, String>>) {
        val uniqueTargets = targets
            .mapNotNull { (rawHost, rawAgent) ->
                val hid = rawHost.trim()
                val aid = rawAgent.trim()
                if (hid.isEmpty() || aid.isEmpty()) null else (hid to aid)
            }
            .distinctBy { (hid, aid) -> "$hid::$aid" }
        if (uniqueTargets.isEmpty()) return

        viewModelScope.launch(Dispatchers.IO) {
            val activeCore = core ?: run {
                postToast("Orbit core not ready")
                return@launch
            }
            var deletedCount = 0
            var firstFailure: Throwable? = null
            val affectedHosts = LinkedHashSet<String>()
            val deletedQueueKeys = HashSet<String>()
            val deletedScopes = HashSet<String>()

            for ((hid, aid) in uniqueTargets) {
                runCatching {
                    activeCore.deleteAgent(hid, aid)
                }.onSuccess {
                    deletedCount += 1
                    affectedHosts.add(hid)
                    val qKey = agentQueueKey(hid, aid)
                    deletedQueueKeys.add(qKey)
                    runningAgentKeys.remove(qKey)
                    notifiedApprovalAgentKeys.remove(qKey)
                    drainingAgentKeys.remove(qKey)
                    OrbitNotificationHelper.cancelAgentNotifications(getApplication(), hid, aid)
                    val scope = "$hid::$aid"
                    deletedScopes.add(scope)
                    composerDraftsByScope.remove(scope)
                }.onFailure { t ->
                    if (firstFailure == null) {
                        firstFailure = t
                    }
                }
            }

            if (deletedScopes.isNotEmpty()) {
                _state.update { prev ->
                    val cleanedQueues = prev.queuedPromptsByAgent - deletedQueueKeys
                    val cleanedExtras = prev.composerExtrasByScope - deletedScopes
                    val selectedKey = prev.selectedHostId?.let { sh ->
                        prev.selectedAgentId?.let { sa -> "$sh::$sa" }
                    }
                    if (selectedKey != null && selectedKey in deletedScopes) {
                        resetContextOccupancyTracking(clearObservedScope = true)
                        prev.copy(
                            selectedAgentId = null,
                            isNewSessionMode = true,
                            agentStage = null,
                            contextOccupancy = null,
                            queuedPromptsByAgent = cleanedQueues,
                            composerExtrasByScope = cleanedExtras,
                        )
                    } else {
                        prev.copy(
                            queuedPromptsByAgent = cleanedQueues,
                            composerExtrasByScope = cleanedExtras,
                        )
                    }
                }
                for (hid in affectedHosts) {
                    if (_state.value.selectedHostId == hid) {
                        reloadHostDetailInternal(hid)
                    } else {
                        refreshCachedHostDetailInternal(hid)
                    }
                }
                refreshSidebarInternal()
            }

            if (deletedCount > 0) {
                postToast(
                    if (deletedCount == 1) {
                        "Emptied 1 archived conversation"
                    } else {
                        "Emptied $deletedCount archived conversations"
                    },
                )
            } else if (firstFailure != null) {
                postToast(extractErrorMessage(firstFailure!!, "Failed to delete archived sessions"))
            }
        }
    }

    // --- Fork / Branch Conversation & Markdown Export ---

    fun forkActiveAgent(
        worktree: Boolean,
        branch: String?,
        title: String?,
        initialPrompt: String?,
    ) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val sourceAgentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode } ?: run {
            postToast("Open an active session first to fork")
            return
        }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                val forked = activeCore.forkAgentRequest(
                    FfiForkAgentRequest(
                        hostId = hostId,
                        sourceAgentId = sourceAgentId,
                        upToSeq = null,
                        worktree = worktree,
                        branch = branch?.trim()?.ifEmpty { null },
                        baseRef = null,
                        title = title?.trim()?.ifEmpty { null },
                        initialPrompt = initialPrompt?.trim()?.ifEmpty { null },
                    )
                )
                if (_state.value.selectedHostId == hostId) {
                    reloadHostDetailInternal(hostId)
                    selectAgent(forked.agent.agentId)
                }
                postToast("Forked conversation")
            } catch (t: Throwable) {
                _state.update { it.copy(lastError = extractErrorMessage(t, "Failed to fork conversation")) }
            }
        }
    }

    private fun copyTextToClipboard(text: String, copiedMessage: String) {
        val app = getApplication<Application>()
        viewModelScope.launch(Dispatchers.Main) {
            val cm = app.getSystemService(Context.CLIPBOARD_SERVICE) as? android.content.ClipboardManager
            cm?.setPrimaryClip(android.content.ClipData.newPlainText("orbit_reply", text))
            postToast(copiedMessage)
        }
    }

    fun copyActiveTranscriptToClipboard(copiedMessage: String) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val agentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode } ?: return
        val app = getApplication<Application>()
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                val exported = activeCore.exportAgentTranscript(
                    hostId = hostId,
                    agentId = agentId,
                    options = FfiExportOptions(
                        format = FfiExportFormat.MARKDOWN,
                        includeThinking = false,
                        includeToolCalls = true,
                        includeTimestamps = true,
                    ),
                )
                withContext(Dispatchers.Main) {
                    val cm = app.getSystemService(Context.CLIPBOARD_SERVICE) as? android.content.ClipboardManager
                    cm?.setPrimaryClip(android.content.ClipData.newPlainText("orbit_transcript", exported.content))
                    postToast(copiedMessage)
                }
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to copy transcript"))
            }
        }
    }

    fun exportActiveTranscriptMarkdown() {
        exportActiveTranscript(FfiExportFormat.MARKDOWN)
    }

    fun exportActiveTranscript(format: FfiExportFormat) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val agentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode } ?: run {
            postToast("Open an active session first to export")
            return
        }
        val app = getApplication<Application>()
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                val exported = activeCore.exportAgentTranscript(
                    hostId = hostId,
                    agentId = agentId,
                    options = FfiExportOptions(
                        format = format,
                        includeThinking = false,
                        includeToolCalls = true,
                        includeTimestamps = true,
                    ),
                )
                val exportDir = File(app.cacheDir, "orbit_exports").apply { mkdirs() }
                val nowMs = System.currentTimeMillis()
                exportDir.listFiles()
                    ?.sortedByDescending { it.lastModified() }
                    ?.forEachIndexed { idx, existing ->
                        if (idx >= 8 || (nowMs - existing.lastModified()) > 3_600_000L) {
                            runCatching { existing.delete() }
                        }
                    }

                val ext = when (format) {
                    FfiExportFormat.MARKDOWN -> "md"
                    FfiExportFormat.JSON -> "json"
                    FfiExportFormat.HTML -> "html"
                }
                val sanitizedStem = exported.suggestedFilename
                    .substringAfterLast('/')
                    .substringAfterLast('\\')
                    .replace(Regex("[^A-Za-z0-9._-]"), "_")
                    .trimStart('.')
                    .removeSuffix(".$ext")
                    .ifBlank { "orbit_transcript" }
                    .take(80)
                val safeName = "$sanitizedStem.$ext"
                val outFile = File(exportDir, safeName)
                require(outFile.canonicalFile.parentFile == exportDir.canonicalFile) {
                    "Refused unsafe export path"
                }
                outFile.writeText(exported.content, Charsets.UTF_8)
                val uri = FileProvider.getUriForFile(
                    app,
                    "${app.packageName}.fileprovider",
                    outFile,
                )
                val fallbackMime = when (format) {
                    FfiExportFormat.MARKDOWN -> "text/markdown"
                    FfiExportFormat.JSON -> "application/json"
                    FfiExportFormat.HTML -> "text/html"
                }
                val shareIntent = Intent(Intent.ACTION_SEND).apply {
                    type = exported.mimeType.ifBlank { fallbackMime }
                    putExtra(Intent.EXTRA_STREAM, uri)
                    putExtra(Intent.EXTRA_SUBJECT, safeName)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                withContext(Dispatchers.Main) {
                    app.startActivity(
                        Intent.createChooser(shareIntent, "Export Transcript")
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    )
                }
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to export transcript"))
            }
        }
    }

    // --- Cloud Sync (Orbit Cloud Sync Worker + D1 E2EE) ---

    fun refreshCloudSyncStatus() {
        viewModelScope.launch(Dispatchers.IO) {
            val st = runCatching { core?.cloudSyncStatus() }.getOrNull()
            if (st != null) {
                _state.update { it.copy(cloudSyncStatus = st) }
            }
        }
    }

    suspend fun generateCloudSyncPassphrase(): String = withContext(Dispatchers.IO) {
        runCatching { core?.cloudSyncGeneratePassphrase() }.getOrNull().orEmpty()
    }

    fun startCloudLogin(
        provider: FfiCloudAuthProvider,
        serverUrlOverride: String? = null,
        onAuthorizeUrl: ((String) -> Unit)? = null,
    ) {
        cloudSyncPollJob?.cancel()
        _state.update { it.copy(cloudSyncBusy = true, cloudSyncError = null) }
        val cleanUrl = serverUrlOverride?.trim()?.ifEmpty { null }
        val providerLabel = if (provider == FfiCloudAuthProvider.GOOGLE) "Google" else "GitHub"
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val flow = core?.cloudSyncStartAuthFlow(provider, cleanUrl)
                    ?: throw IllegalStateException("Core not ready")
                _state.update { it.copy(cloudSyncAuthFlow = flow, cloudSyncBusy = false) }
                onAuthorizeUrl?.let { open ->
                    withContext(Dispatchers.Main) { open(flow.authorizeUrl) }
                }
                cloudSyncPollJob = viewModelScope.launch(Dispatchers.IO) {
                    var intervalMs = (flow.intervalSecs.toLong().coerceAtLeast(2L)) * 1000L
                    val deadlineMs = SystemClock.elapsedRealtime() + flow.expiresInSecs.toLong() * 1000L
                    var completed = false
                    while (SystemClock.elapsedRealtime() < deadlineMs) {
                        delay(intervalMs)
                        val poll = runCatching {
                            core?.cloudSyncPollAuthFlow(flow.flowId, flow.pollSecret, cleanUrl)
                        }.getOrNull() ?: continue
                        when (poll.status) {
                            FfiCloudSyncDevicePollStatus.PENDING -> Unit
                            FfiCloudSyncDevicePollStatus.SLOW_DOWN -> {
                                val nextSecs = poll.intervalSecs?.toLong()?.coerceAtLeast(3L) ?: 5L
                                intervalMs = maxOf(intervalMs + 2_000L, nextSecs * 1000L)
                            }
                            FfiCloudSyncDevicePollStatus.AUTHORIZED -> {
                                completed = true
                                val nextStatus = poll.syncStatus ?: runCatching { core?.cloudSyncStatus() }.getOrNull()
                                _state.update {
                                    it.copy(
                                        cloudSyncAuthFlow = null,
                                        cloudSyncStatus = nextStatus ?: it.cloudSyncStatus,
                                        cloudSyncError = null,
                                    )
                                }
                                reloadFleetInternal()
                                _state.value.selectedHostId?.let { reloadHostDetailInternal(it) }
                                postToast("Signed in with $providerLabel")
                                break
                            }
                            FfiCloudSyncDevicePollStatus.EXPIRED,
                            FfiCloudSyncDevicePollStatus.DENIED -> {
                                completed = true
                                _state.update {
                                    it.copy(
                                        cloudSyncAuthFlow = null,
                                        cloudSyncError = poll.error ?: "$providerLabel sign-in did not complete.",
                                    )
                                }
                                break
                            }
                        }
                    }
                    if (!completed) {
                        _state.update {
                            it.copy(
                                cloudSyncAuthFlow = null,
                                cloudSyncError = "$providerLabel sign-in timed out. Please try again.",
                            )
                        }
                    }
                }
            } catch (t: Throwable) {
                _state.update {
                    it.copy(
                        cloudSyncBusy = false,
                        cloudSyncError = extractErrorMessage(t, "Failed to start $providerLabel sign-in"),
                    )
                }
            }
        }
    }

    fun cancelCloudLogin() {
        cloudSyncPollJob?.cancel()
        cloudSyncPollJob = null
        _state.update { it.copy(cloudSyncAuthFlow = null, cloudSyncBusy = false) }
    }

    fun unlockCloudSyncWithPassphrase(passphrase: String) {
        val clean = passphrase.trim()
        if (clean.isEmpty()) return
        _state.update { it.copy(cloudSyncBusy = true, cloudSyncError = null) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val res = core?.cloudSyncUnlockWithPassphrase(clean)
                val st = runCatching { core?.cloudSyncStatus() }.getOrNull()
                _state.update { it.copy(cloudSyncStatus = st ?: it.cloudSyncStatus, cloudSyncBusy = false) }
                reloadFleetInternal()
                _state.value.selectedHostId?.let { reloadHostDetailInternal(it) }
                val summary = res?.let { "Synced rev #${it.vaultRevision}" } ?: "Cloud vault unlocked"
                postToast(summary)
            } catch (t: Throwable) {
                _state.update {
                    it.copy(
                        cloudSyncBusy = false,
                        cloudSyncError = extractErrorMessage(t, "Failed to unlock cloud vault"),
                    )
                }
            }
        }
    }

    fun syncCloudNow() {
        _state.update { it.copy(cloudSyncBusy = true, cloudSyncError = null) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val res = core?.cloudSyncNow()
                val st = runCatching { core?.cloudSyncStatus() }.getOrNull()
                _state.update { it.copy(cloudSyncStatus = st ?: it.cloudSyncStatus, cloudSyncBusy = false) }
                reloadFleetInternal()
                _state.value.selectedHostId?.let { reloadHostDetailInternal(it) }
                val summary = res?.let { "Synced · rev #${it.vaultRevision}" } ?: "Cloud sync complete"
                postToast(summary)
            } catch (t: Throwable) {
                _state.update {
                    it.copy(
                        cloudSyncBusy = false,
                        cloudSyncError = extractErrorMessage(t, "Cloud sync failed"),
                    )
                }
            }
        }
    }

    fun setCloudAutoSync(enabled: Boolean) {
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.cloudSyncSetAutoSync(enabled) }
                .onSuccess { st ->
                    if (st != null) {
                        _state.update { it.copy(cloudSyncStatus = st) }
                    }
                }
        }
    }

    fun logoutCloudSync(clearLocalHosts: Boolean = false) {
        cancelCloudLogin()
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val st = core?.cloudSyncLogout(clearLocalHosts)
                _state.update {
                    it.copy(
                        cloudSyncStatus = st ?: it.cloudSyncStatus,
                        cloudSyncError = null,
                    )
                }
                if (clearLocalHosts) {
                    reloadFleetInternal()
                }
                postToast("Disconnected Cloud Sync")
            } catch (t: Throwable) {
                _state.update { it.copy(cloudSyncError = extractErrorMessage(t, "Failed to disconnect")) }
            }
        }
    }

    // --- Zero-Passphrase Cloud Sync & 1-Scan Device Link QR ---

    fun setCloudManualPassphraseMode(requireManual: Boolean) {
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.cloudSyncSetManualPassphraseMode(requireManual) }
                .onSuccess { st ->
                    if (st != null) {
                        _state.update { it.copy(cloudSyncStatus = st) }
                    }
                }
                .onFailure { t ->
                    _state.update { it.copy(cloudSyncError = extractErrorMessage(t, "Failed to update unlock mode")) }
                }
        }
    }

    suspend fun exportCloudSyncDeviceLinkUri(): String = withContext(Dispatchers.IO) {
        checkNotNull(core ?: coreReady.await()).cloudSyncExportDeviceLinkUri()
    }

    fun importCloudSyncDeviceLinkUri(uri: String, onSuccess: (() -> Unit)? = null) {
        val clean = uri.trim()
        if (clean.isEmpty()) return
        _state.update { it.copy(cloudSyncBusy = true, cloudSyncError = null) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val readyCore = core ?: coreReady.await() ?: throw IllegalStateException("Orbit core not ready")
                val res = readyCore.cloudSyncImportDeviceLinkUri(clean)
                val st = runCatching { readyCore.cloudSyncStatus() }.getOrNull()
                _state.update {
                    it.copy(
                        cloudSyncStatus = st ?: it.cloudSyncStatus,
                        cloudSyncBusy = false,
                        cloudSyncError = null,
                    )
                }
                reloadFleetInternal()
                _state.value.selectedHostId?.let { reloadHostDetailInternal(it) }
                postToast("Device linked · rev #${res.vaultRevision}")
                onSuccess?.let { viewModelScope.launch(Dispatchers.Main) { it() } }
            } catch (t: Throwable) {
                val msg = extractErrorMessage(t, "Failed to import Device Link URI")
                _state.update { it.copy(cloudSyncBusy = false, cloudSyncError = msg, lastError = msg) }
            }
        }
    }

    // --- Real Push Notification Device Registration (`registerPushDevice` UniFFI RPC) ---

    private val registrationMutex = kotlinx.coroutines.sync.Mutex()
    private val registeredHostTokens = mutableMapOf<String, String>()

    fun registerPushToken(platform: String, token: String) {
        val cleanToken = token.trim()
        if (cleanToken.isEmpty()) return
        viewModelScope.launch(Dispatchers.IO) {
            val activeCore = core ?: coreReady.await() ?: return@launch
            val app = getApplication<Application>()
            val deviceId = OrbitRepository.getOrCreateDeviceId(app)
            val deviceName = OrbitRepository.deviceDisplayName()
            // Persist local push token metadata first
            runCatching { activeCore.registerPushToken(platform, cleanToken) }
                .onSuccess { st -> _state.update { it.copy(pushRegistrationStatus = st) } }
            // Register across all paired hosts via canonical daemon RPC `registerPushDevice`
            val hostIds = _state.value.hosts.map { it.hostId }
            val req = FfiRegisterPushDeviceRequest(
                deviceId = deviceId,
                platform = FfiPushPlatform.FCM,
                deviceName = deviceName,
                deviceToken = cleanToken,
                sandbox = BuildConfig.DEBUG,
                liveActivityToken = null,
            )
            registrationMutex.withLock {
                hostIds.forEach { hostId ->
                    if (registeredHostTokens[hostId] != cleanToken) {
                        runCatching { activeCore.registerPushDevice(hostId, req) }.onSuccess { snapshot ->
                            registeredHostTokens[hostId] = cleanToken
                            _state.update { if (it.selectedHostId == hostId) it.copy(pushDevicesSnapshot = snapshot) else it }
                        }
                    }
                }
            }
        }
    }

    fun refreshPushDevices(hostId: String? = _state.value.selectedHostId) {
        val targetHost = hostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            val activeCore = core ?: return@launch
            runCatching { activeCore.listPushDevices(targetHost) }
                .onSuccess { snap -> _state.update { if (it.selectedHostId == targetHost) it.copy(pushDevicesSnapshot = snap) else it } }
        }
    }

    fun updateHostPushPreferences(prefsUpdate: PushPreferences) {
        val hostId = _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            val activeCore = core ?: return@launch
            runCatching {
                activeCore.updatePushPreferences(
                    hostId = hostId,
                    req = UpdatePushPreferencesRequest(
                        preferences = prefsUpdate,
                        gatewayAuthToken = null,
                        keepExistingGatewayToken = true,
                    ),
                )
            }.onSuccess { snap ->
                _state.update { it.copy(pushDevicesSnapshot = snap) }
                postToast("Push preferences saved")
            }.onFailure { t ->
                postToast(extractErrorMessage(t, "Failed to save push preferences"))
            }
        }
    }

    fun sendTestPushNotification() {
        val hostId = _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            val activeCore = core ?: return@launch
            val deviceId = OrbitRepository.getOrCreateDeviceId(getApplication())
            runCatching { activeCore.testPushNotification(hostId, deviceId) }
                .onSuccess { res -> postToast(res.detail.ifBlank { "Test push sent (${res.delivered}/${res.attempted})" }) }
                .onFailure { t -> postToast(extractErrorMessage(t, "Test push failed")) }
        }
    }

    fun unregisterPushToken() {
        viewModelScope.launch(Dispatchers.IO) {
            val activeCore = core
            val deviceId = OrbitRepository.getOrCreateDeviceId(getApplication())
            _state.value.hosts.forEach { host ->
                runCatching { activeCore?.unregisterPushDevice(host.hostId, deviceId) }
            }
            registrationMutex.withLock { registeredHostTokens.clear() }
            runCatching { activeCore?.unregisterPushToken(OrbitFirebaseMessagingBridge.PLATFORM_ANDROID_FCM) }
            OrbitFirebaseMessagingBridge.clearToken(getApplication())
            val st = runCatching { activeCore?.pushRegistrationStatus() }.getOrNull()
            _state.update { it.copy(pushRegistrationStatus = st, pushDevicesSnapshot = null) }
        }
    }

    // --- Global Overview, Safe Batch Approvals & Personal Agent Dispatch ---

    fun openGlobalOverview() {
        _state.update { it.copy(showGlobalOverview = true, lastError = null) }
        refreshRouterAndMesh()
        refreshOverviewPendingDecisions()
    }

    fun closeGlobalOverview() {
        _state.update { it.copy(showGlobalOverview = false) }
    }

    private val overviewGeneration = AtomicLong()
    private val guardianAuditCache = ConcurrentHashMap<String, Pair<Long, List<GuardianAuditEntry>>>()

    fun refreshOverviewPendingDecisions() {
        val generation = overviewGeneration.incrementAndGet()
        viewModelScope.launch(Dispatchers.IO) {
            val activeCore = core ?: return@launch
            val cur = _state.value
            val hostNameById = cur.hosts.associate { it.hostId to it.displayName }

            val perHostResults = coroutineScope {
                cur.hosts.map { host ->
                    async(Dispatchers.IO) {
                        val detail = runCatching { activeCore.hostDetail(host.hostId) }.getOrNull()
                            ?: return@async (emptyList<Pair<String, FfiAgentCard>>() to emptyList<OverviewPendingDecision>())
                        val hostSessions = detail.agents
                            .filter { it.archivedAtRfc3339 == null }
                            .map { host.hostId to it }
                        val awaitingAgents = detail.agents.filter { it.isAwaitingPermission }
                        val audits = if (awaitingAgents.isNotEmpty()) {
                            val nowMs = SystemClock.elapsedRealtime()
                            val cached = guardianAuditCache[host.hostId]
                            if (cached != null && (nowMs - cached.first) < GUARDIAN_AUDIT_CACHE_TTL_MS) {
                                cached.second
                            } else {
                                val fetched = withTimeoutOrNull(GUARDIAN_CONFIG_RPC_TIMEOUT_MS) {
                                    runCatching { activeCore.getGuardianConfig(host.hostId).recentAudits }.getOrNull()
                                }
                                if (fetched != null) {
                                    guardianAuditCache[host.hostId] = nowMs to fetched
                                    fetched
                                } else {
                                    cached?.second.orEmpty()
                                }
                            }
                        } else {
                            emptyList()
                        }

                        val hostDecisions = mutableListOf<OverviewPendingDecision>()
                        awaitingAgents.forEach { agent ->
                            val delta = runCatching {
                                activeCore.agentStageDelta(host.hostId, agent.agentId, 0uL)
                            }.getOrNull() ?: return@forEach
                            delta.pendingPermissions
                                .filterIsInstance<FfiTimelineItem.PermissionRequest>()
                                .filter { it.resolvedDecision == null }
                                .forEach { perm ->
                                    val assessment = audits
                                        .filter { it.agentId == agent.agentId && it.requestId == perm.requestId }
                                        .maxByOrNull { it.decidedAtMs }
                                        ?.assessment
                                    hostDecisions.add(
                                        OverviewPendingDecision(
                                            hostId = host.hostId,
                                            hostName = hostNameById[host.hostId] ?: host.hostId,
                                            agentId = agent.agentId,
                                            agentTitle = agent.title.ifBlank {
                                                OrbitFormatters.providerLabel(agent.provider)
                                            },
                                            permission = perm,
                                            isSafeLowRisk = OverviewSafetyReducer.isSafeLowRiskBatchCandidate(
                                                perm,
                                                assessment,
                                            ),
                                            isPlanApproval = PlanApprovalReducer.detectPlanApproval(perm) != null,
                                            riskLevel = assessment?.riskLevel,
                                        )
                                    )
                                }
                        }
                        hostSessions to hostDecisions
                    }
                }.awaitAll()
            }

            val sessions = mutableListOf<Pair<String, FfiAgentCard>>()
            val collected = mutableListOf<OverviewPendingDecision>()
            val seenKeys = HashSet<Triple<String, String, String>>()
            perHostResults.forEach { (hostSessions, hostDecisions) ->
                sessions.addAll(hostSessions)
                hostDecisions.forEach { decision ->
                    val key = Triple(decision.hostId, decision.agentId, decision.permission.requestId)
                    if (seenKeys.add(key)) {
                        collected.add(decision)
                    }
                }
            }
            val recent = sessions.sortedByDescending { it.second.updatedAtRfc3339 }
            _state.update {
                if (overviewGeneration.get() == generation) {
                    it.copy(overviewPendingDecisions = collected, fleetSessions = recent)
                } else {
                    it
                }
            }
        }
    }

    fun resolvePermissionForHost(
        hostId: String,
        agentId: String,
        requestId: String,
        decision: String,
    ) {
        viewModelScope.launch(Dispatchers.IO) {
            try {
                guardianAuditCache.remove(hostId)
                core?.resolvePermission(hostId, agentId, requestId, decision)
                reloadFleetInternal()
                reloadHostDetailIfSelected(hostId)
                if (_state.value.selectedHostId == hostId && _state.value.selectedAgentId == agentId) {
                    reloadStageInternal(hostId, agentId)
                }
                _timelineChangeEvents.tryEmit(hostId to agentId)
                refreshOverviewPendingDecisions()
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to resolve approval"))
            }
        }
    }

    fun selectHostAndAgent(hostId: String, agentId: String) {
        val cleanHost = hostId.trim()
        val cleanAgent = agentId.trim()
        if (cleanHost.isEmpty() || cleanAgent.isEmpty()) return
        val prevSnapshot = _state.value
        if (prevSnapshot.selectedHostId == cleanHost) {
            _state.update { it.copy(showGlobalOverview = false) }
            selectAgent(cleanAgent)
            return
        }
        pendingDeepLink = null
        val navGen = navigationGeneration.incrementAndGet()
        modelSelectionGeneration.incrementAndGet()
        val usageGen = usageInsightsGeneration.incrementAndGet()
        resetContextOccupancyTracking(clearObservedScope = true)
        OrbitNotificationHelper.cancelAgentNotifications(getApplication(), cleanHost, cleanAgent)

        val prevScope = composerScopeKey(
            prevSnapshot.selectedHostId,
            prevSnapshot.selectedAgentId,
            prevSnapshot.isNewSessionMode,
        )
        saveComposerTextForScope(prevScope, prevSnapshot.composer.text)
        val nextScope = composerScopeKey(cleanHost, cleanAgent, false)
        val restoredText = nextScope?.let { composerDraftsByScope[it] }.orEmpty()
        prefs.edit().putString(KEY_LAST_HOST_ID, cleanHost).apply()

        _state.update { prev ->
            val cachedDetail = prev.detailForHost(cleanHost)
            val cachedAgent = cachedDetail?.agents?.firstOrNull { it.agentId == cleanAgent }
            val keepStage = prev.agentStage?.hostId == cleanHost && prev.agentStage.agent?.agentId == cleanAgent
            val (nextComposer, nextExtrasMap) = transitionScopedComposerInState(prev, nextScope, restoredText)
            prev.copy(
                selectedHostId = cleanHost,
                hostSelectionEpoch = prev.nextHostSelectionEpoch(cleanHost),
                hostDetail = cachedDetail,
                selectedAgentId = cleanAgent,
                isNewSessionMode = false,
                showGlobalOverview = false,
                activeCwd = cachedAgent?.cwd?.takeIf { it.isNotBlank() } ?: "~",
                composer = nextComposer,
                composerExtrasByScope = nextExtrasMap,
                agentStage = if (keepStage) prev.agentStage else null,
                contextOccupancy = null,
                usageInsights = null,
                gitReview = null,
                terminalScreen = null,
                pushDevicesSnapshot = null,
                workspaceFiles = emptyList(),
                isLoadingOlderTurns = false,
                stageHasOlderTurns = if (keepStage) prev.stageHasOlderTurns else false,
                stageOldestLoadedSeq = if (keepStage) prev.stageOldestLoadedSeq else 0uL,
                stageWindowStartTurnIndex = if (keepStage) prev.stageWindowStartTurnIndex else 0u,
                stageAuxRevision = if (keepStage) prev.stageAuxRevision else 0uL,
                lastError = null,
            )
        }

        viewModelScope.launch(Dispatchers.IO) {
            val activeCore = core ?: coreReady.await() ?: return@launch
            connectHostIfDisconnected(activeCore, cleanHost)
            if (navigationGeneration.get() != navGen || _state.value.selectedHostId != cleanHost) return@launch
            reloadHostDetailInternal(cleanHost)
            if (navigationGeneration.get() != navGen) return@launch
            val curBeforeHydrate = _state.value
            if (curBeforeHydrate.selectedHostId != cleanHost || curBeforeHydrate.isNewSessionMode || curBeforeHydrate.selectedAgentId != cleanAgent) {
                return@launch
            }
            hydrateRemoteSyncedComposerDraft(cleanHost, cleanAgent, false)
            val matchedSeq = curBeforeHydrate.detailForHost(cleanHost)
                ?.agents
                ?.firstOrNull { it.agentId == cleanAgent }
                ?.latestSeq ?: 0uL
            markAgentSeenThrottled(cleanHost, cleanAgent, matchedSeq, immediate = true, force = true, targetCore = activeCore)
            runCatching { activeCore.openAgentTimeline(cleanHost, cleanAgent) }
            if (navigationGeneration.get() != navGen) return@launch
            reloadStageInternal(cleanHost, cleanAgent)
            runCatching { activeCore.refreshProviderModels(cleanHost, false) }
            runCatching { activeCore.refreshQuotas(cleanHost) }
            refreshUsageInsightsInternal(cleanHost, _state.value.usageInsightsDays, usageGen)
            if (navigationGeneration.get() != navGen) return@launch
            val curForGit = _state.value
            if (curForGit.selectedHostId != cleanHost || curForGit.isNewSessionMode || curForGit.selectedAgentId != cleanAgent) {
                return@launch
            }
            val cwd = curForGit.activeCwd
            runCatching { activeCore.fetchWorkspaceFiles(cleanHost, cwd) }
            runCatching { activeCore.fetchGitStatus(cleanHost, cwd) }
            runCatching { activeCore.fetchGitDiff(cleanHost, cwd, null, curForGit.gitStagedMode) }
            if (navigationGeneration.get() != navGen) return@launch
            val files = runCatching { activeCore.workspaceFiles(cleanHost, cwd) }.getOrNull().orEmpty()
            val review = runCatching { activeCore.gitReview(cleanHost, cwd, null) }.getOrNull()
            _state.update { prev ->
                if (prev.selectedHostId != cleanHost || prev.isNewSessionMode || prev.selectedAgentId != cleanAgent) {
                    prev
                } else {
                    prev.copy(workspaceFiles = files, gitReview = review)
                }
            }
            refreshSidebarInternal()
        }
    }

    fun resolvePermissionsBatchSafe(
        hostId: String,
        permissionsByAgent: List<Pair<String, FfiTimelineItem.PermissionRequest>>,
    ) {
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = core ?: return@launch
                guardianAuditCache.remove(hostId)
                val audits = activeCore.getGuardianConfig(hostId).recentAudits
                val safeItems = permissionsByAgent.groupBy { it.first }.flatMap { (agentId, rows) ->
                    val requested = rows.map { it.second.requestId }.toSet()
                    activeCore.agentStageDelta(hostId, agentId, 0uL).pendingPermissions
                        .filterIsInstance<FfiTimelineItem.PermissionRequest>()
                        .filter { p ->
                            p.requestId in requested && OverviewSafetyReducer.isSafeLowRiskBatchCandidate(p,
                                audits.filter { it.agentId == agentId && it.requestId == p.requestId }
                                    .maxByOrNull { it.decidedAtMs }?.assessment)
                        }.map { FfiPermissionRequestId(agentId, it.requestId) }
                }
                if (safeItems.isEmpty()) {
                    refreshOverviewPendingDecisions()
                    return@launch
                }
                val res = activeCore.resolvePermissionsBatch(hostId, safeItems, "allow")
                reloadFleetInternal()
                reloadHostDetailInternal(hostId)
                _state.value.selectedAgentId?.let { aid ->
                    if (_state.value.selectedHostId == hostId) reloadStageInternal(hostId, aid)
                }
                refreshOverviewPendingDecisions()
                postToast("Approved ${res.resolvedCount} safe requests")
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Batch approval failed"))
            }
        }
    }

    fun resolvePlanApproval(
        requestId: String,
        action: PlanApprovalAction,
        originalMarkdown: String,
        draftMarkdown: String,
        feedback: String,
        buildMode: uniffi.orbit_ffi_uniffi.SessionMode? = null,
        hostIdOverride: String? = null,
        agentIdOverride: String? = null,
    ) {
        val cur = _state.value
        val hostId = hostIdOverride?.trim()?.takeIf { it.isNotEmpty() } ?: cur.selectedHostId ?: return
        val agentId = agentIdOverride?.trim()?.takeIf { it.isNotEmpty() } ?: cur.selectedAgentId ?: return
        val payload = PlanApprovalReducer.buildSubmitPayload(
            action = action,
            originalMarkdown = originalMarkdown,
            draftMarkdown = draftMarkdown,
            feedback = feedback,
        )
        viewModelScope.launch(Dispatchers.IO) {
            try {
                core?.resolvePlanApproval(
                    hostId = hostId,
                    agentId = agentId,
                    permissionRequestId = requestId,
                    action = payload.action,
                    editedPlanMarkdown = payload.editedPlanMarkdown,
                    feedback = payload.feedback,
                    targetMode = payload.targetMode?.let { buildMode },
                )
                if (_state.value.selectedHostId == hostId && _state.value.selectedAgentId == agentId) {
                    reloadStageInternal(hostId, agentId)
                }
                reloadHostDetailIfSelected(hostId)
                _timelineChangeEvents.tryEmit(hostId to agentId)
                refreshOverviewPendingDecisions()
            } catch (t: Throwable) {
                val msg = extractErrorMessage(t, "Failed to resolve plan approval")
                if (hostIdOverride != null || agentIdOverride != null) {
                    postToast(msg)
                } else {
                    _state.update { it.copy(lastError = msg) }
                }
            }
        }
    }

    fun sendPersonalAgentPrompt(promptText: String, onSent: () -> Unit) {
        val trimmed = promptText.trim()
        if (trimmed.isEmpty()) return
        val cur = _state.value
        val routerHost = cur.routerHosts.firstOrNull { it.activeRouterAgentId != null && it.online }
            ?: cur.routerHosts.firstOrNull { it.routerEnabled && it.online }
        val activeRouterAgentId = routerHost?.activeRouterAgentId

        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = core ?: throw IllegalStateException("Orbit core not ready")
                if (routerHost == null || activeRouterAgentId == null) {
                    // Do NOT open legacy RouterSheet (`H-54`): direct the user cleanly to Settings -> Hosts.
                    postToast("Personal Agent is not active. Check your host in Settings → Hosts.")
                    return@launch
                }
                activeCore.sendPrompt(routerHost.hostId, activeRouterAgentId, trimmed)
                withContext(Dispatchers.Main) {
                    onSent()
                    selectHostAndAgent(routerHost.hostId, activeRouterAgentId)
                }
            } catch (t: Throwable) {
                _state.update { it.copy(lastError = extractErrorMessage(t, "Failed to send to Personal Agent")) }
            }
        }
    }

    // --- Tail Pagination & Delivery Interruption ---

    fun loadOlderTimeline(limitEvents: UInt = 200u) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val agentId = cur.selectedAgentId?.takeIf { !cur.isNewSessionMode } ?: return
        if (cur.isLoadingOlderTurns || !cur.stageHasOlderTurns) return
        _state.update { it.copy(isLoadingOlderTurns = true) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val loadedMore = core?.loadOlderAgentTimeline(hostId, agentId, limitEvents) ?: false
                reloadStageInternal(hostId, agentId)
                if (loadedMore) delay(8_000) // Remote pages arrive via TimelineChanged after the RPC returns.
                _state.update {
                    if (it.selectedHostId == hostId && it.selectedAgentId == agentId && it.stageOldestLoadedSeq == cur.stageOldestLoadedSeq)
                        it.copy(isLoadingOlderTurns = false) else it
                }
            } catch (t: Throwable) {
                _state.update { it.copy(isLoadingOlderTurns = false) }
                postToast(extractErrorMessage(t, "Failed to load earlier history"))
            }
        }
    }

    fun interruptAgentAndContinue(
        hostIdOverride: String? = null,
        agentIdOverride: String? = null,
    ) {
        val cur = _state.value
        val hostId = hostIdOverride?.trim()?.takeIf { it.isNotEmpty() } ?: cur.selectedHostId ?: return
        val agentId = agentIdOverride?.trim()?.takeIf { it.isNotEmpty() }
            ?: cur.selectedAgentId?.takeIf { !cur.isNewSessionMode }
            ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.interruptAgentAndContinue(hostId, agentId) }
                .onSuccess {
                    if (_state.value.selectedHostId == hostId && _state.value.selectedAgentId == agentId) {
                        reloadStageInternal(hostId, agentId)
                    }
                    reloadHostDetailIfSelected(hostId)
                    _timelineChangeEvents.tryEmit(hostId to agentId)
                    postToast("Interrupted & delivering queued message")
                }
                .onFailure { t ->
                    postToast(extractErrorMessage(t, "Failed to interrupt & deliver"))
                }
        }
    }

    // --- File Explorer & Syntax-Highlighted Code Viewer ---

    suspend fun readFile(host: String, cwd: String, path: String): FfiWorkspaceFile = withContext(Dispatchers.IO) {
        checkNotNull(core ?: coreReady.await()).readWorkspaceFile(host, cwd, path)
    }

    suspend fun createProjectHooks(host: String, cwd: String) = withContext(Dispatchers.IO) {
        checkNotNull(core).createWorkspaceEntry(uniffi.orbit_ffi_uniffi.FfiCreateWorkspaceEntryRequest(
            host, cwd, ".orbit/hooks.json", false, """{"version":1,"hooks":[]}"""))
    }

    suspend fun providerTimeline(host: String, parent: String, id: String, open: Boolean) = withContext(Dispatchers.IO) {
        val activeCore = checkNotNull(core)
        if (open) activeCore.openProviderSubagentTimeline(host, parent, id)
        activeCore.providerSubagentTimeline(host, parent, id)
    }

    suspend fun saveFile(file: FfiWorkspaceFile, text: String): Boolean = withContext(Dispatchers.IO) {
        require(file.writable && !file.truncated && !file.etag.isNullOrEmpty())
        val result = checkNotNull(core).writeWorkspaceFile(uniffi.orbit_ffi_uniffi.FfiWriteWorkspaceFileRequest(
            file.hostId, file.cwd, file.path, text, file.etag, false))
        result.conflict == null
    }

    // --- Git Write Operations (Stage, Unstage, Commit, Generate Message, PR, Conflicts, Stash) ---

    fun refreshGitExtras() {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val cwd = cur.activeCwd
        viewModelScope.launch(Dispatchers.IO) {
            val activeCore = core ?: return@launch
            val pr = runCatching { activeCore.gitPrStatus(hostId, cwd) }.getOrNull()
            val conflicts = runCatching { activeCore.gitConflicts(hostId, cwd).files }.getOrDefault(emptyList())
            val stashes = runCatching { activeCore.gitStashList(hostId, cwd).entries }.getOrDefault(emptyList())
            _state.update {
                if (it.selectedHostId != hostId || it.activeCwd != cwd) return@update it
                it.copy(
                    gitPrStatus = pr,
                    gitConflicts = conflicts,
                    gitStashes = stashes,
                )
            }
        }
    }

    fun gitStagePaths(paths: List<String>, all: Boolean) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val cwd = cur.activeCwd
        _state.update { it.copy(gitMutationBusy = true) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                checkNotNull(core).gitStagePaths(hostId, cwd, paths, all)
                loadGitReview(cwd = cwd, path = cur.gitSelectedPath)
                postToast(if (all) "Staged all changes" else "Staged ${paths.size} file(s)")
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to stage files"))
            } finally {
                _state.update { it.copy(gitMutationBusy = false) }
            }
        }
    }

    fun gitUnstagePaths(paths: List<String>, all: Boolean) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val cwd = cur.activeCwd
        _state.update { it.copy(gitMutationBusy = true) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                checkNotNull(core).gitUnstagePaths(hostId, cwd, paths, all)
                loadGitReview(cwd = cwd, path = cur.gitSelectedPath)
                postToast(if (all) "Unstaged all changes" else "Unstaged ${paths.size} file(s)")
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to unstage files"))
            } finally {
                _state.update { it.copy(gitMutationBusy = false) }
            }
        }
    }

    fun gitGenerateCommitMessage() {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val cwd = cur.activeCwd
        _state.update { it.copy(gitMutationBusy = true) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val res = checkNotNull(core).gitGenerateCommitMessage(hostId, cwd)
                _state.update { if (it.selectedHostId == hostId && it.activeCwd == cwd) it.copy(generatedCommitMessage = res.message, gitMutationBusy = false) else it.copy(gitMutationBusy = false) }
            } catch (t: Throwable) {
                _state.update { it.copy(gitMutationBusy = false) }
                postToast(extractErrorMessage(t, "Failed to generate commit message"))
            }
        }
    }

    fun consumeGeneratedCommitMessage() {
        _state.update { it.copy(generatedCommitMessage = null) }
    }

    fun gitCommit(message: String, amend: Boolean = false, onCommitted: () -> Unit = {}) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val cwd = cur.activeCwd
        val trimmed = message.trim()
        if (trimmed.isEmpty()) return
        _state.update { it.copy(gitMutationBusy = true) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val res = checkNotNull(core).gitCommit(hostId, cwd, trimmed, amend)
                loadGitReview(cwd = cwd, path = cur.gitSelectedPath)
                refreshGitExtras()
                postToast("Committed ${res.shortSha}")
                withContext(Dispatchers.Main) { onCommitted() }
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Git commit failed"))
            } finally {
                _state.update { it.copy(gitMutationBusy = false) }
            }
        }
    }

    fun gitCreatePr(title: String, body: String, base: String?, draft: Boolean, onCreated: () -> Unit = {}) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val cwd = cur.activeCwd
        if (title.isBlank()) return
        _state.update { it.copy(gitMutationBusy = true) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val res = checkNotNull(core).gitCreatePr(hostId, cwd, title.trim(), body.trim(), base?.trim()?.ifEmpty { null }, draft)
                refreshGitExtras()
                postToast("Created PR #${res.number}".trim())
                withContext(Dispatchers.Main) { onCreated() }
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to create Pull Request"))
            } finally {
                _state.update { it.copy(gitMutationBusy = false) }
            }
        }
    }

    fun gitResolveConflict(path: String, resolution: GitConflictResolution, expectedSha256: String?) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val cwd = cur.activeCwd
        _state.update { it.copy(gitMutationBusy = true) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                core?.gitResolveConflict(hostId, cwd, path, null, resolution, true, expectedSha256)
                loadGitReview(cwd = cwd, path = cur.gitSelectedPath)
                refreshGitExtras()
                postToast("Resolved conflict in ${OrbitFormatters.shortPath(path)}")
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to resolve conflict"))
            } finally {
                _state.update { it.copy(gitMutationBusy = false) }
            }
        }
    }

    fun gitStashSave(message: String? = null, includeUntracked: Boolean = true) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val cwd = cur.activeCwd
        _state.update { it.copy(gitMutationBusy = true) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                core?.gitStashSave(hostId, cwd, message?.trim()?.ifEmpty { null }, includeUntracked)
                loadGitReview(cwd = cwd, path = cur.gitSelectedPath)
                refreshGitExtras()
                postToast("Saved working tree to stash")
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to stash changes"))
            } finally {
                _state.update { it.copy(gitMutationBusy = false) }
            }
        }
    }

    fun gitStashPop(stashRef: String, expectedOid: String?) {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        val cwd = cur.activeCwd
        _state.update { it.copy(gitMutationBusy = true) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                core?.gitStashPop(hostId, cwd, stashRef, expectedOid)
                loadGitReview(cwd = cwd, path = cur.gitSelectedPath)
                refreshGitExtras()
                postToast("Popped $stashRef")
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to pop stash"))
            } finally {
                _state.update { it.copy(gitMutationBusy = false) }
            }
        }
    }

    // --- Automations Creation, Permission Rules (Hooks) & Guardian ---

    fun startGoalRun(
        objective: String,
        criteria: List<String>,
        verifyCommand: String?,
        maxIterations: UInt?,
        hostId: String? = null,
    ) {
        val cur = _state.value
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: cur.selectedHostId ?: return
        val targetDetail = cur.detailForHost(targetHostId)
        val agentId = (if (targetHostId == cur.selectedHostId) cur.selectedAgentId else null)
            ?: targetDetail?.agents?.firstOrNull()?.agentId
            ?: run {
                postToast("Open or create a session first to start a Goal")
                return
            }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                core?.startGoal(
                    StartGoalRunRequest(
                        hostId = targetHostId,
                        agentId = agentId,
                        objective = objective.trim(),
                        criteria = criteria.filter { it.isNotBlank() },
                        verifyCommand = verifyCommand?.trim()?.ifEmpty { null },
                        maxIterations = maxIterations,
                        maxDurationSecs = null,
                        replaceExisting = false,
                        dispatchInitialPrompt = null,
                    )
                )
                refreshAutomations(targetHostId)
                postToast("Goal started")
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to start goal"))
            }
        }
    }

    fun createMonitorWatch(
        name: String,
        kind: MonitorKind,
        expiresInSecs: ULong? = null,
        hostId: String? = null,
    ) {
        val cur = _state.value
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: cur.selectedHostId ?: return
        val targetDetail = cur.detailForHost(targetHostId)
        val agentId = (if (targetHostId == cur.selectedHostId) cur.selectedAgentId else null)
            ?: targetDetail?.agents?.firstOrNull()?.agentId
            ?: run {
                postToast("Open or create a session first to add a Monitor")
                return
            }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                core?.createMonitor(
                    StartMonitorWatchRequest(
                        hostId = targetHostId,
                        agentId = agentId,
                        name = name.trim(),
                        kind = kind,
                        expiresInSecs = expiresInSecs,
                    )
                )
                refreshAutomations(targetHostId)
                postToast("Monitor created")
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to create monitor"))
            }
        }
    }

    fun createConditionalTimer(
        durationSecs: ULong,
        prompt: String,
        condition: TimerCondition = TimerCondition.Never,
        hostId: String? = null,
    ) {
        val cur = _state.value
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: cur.selectedHostId ?: return
        val targetDetail = cur.detailForHost(targetHostId)
        val agentId = (if (targetHostId == cur.selectedHostId) cur.selectedAgentId else null)
            ?: targetDetail?.agents?.firstOrNull()?.agentId
            ?: run {
                postToast("Open a session first to arm a timer")
                return
            }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                core?.createTimer(targetHostId, agentId, durationSecs, prompt.trim(), condition)
                refreshAutomations(targetHostId)
                postToast("Timer armed")
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to create timer"))
            }
        }
    }

    fun startSimpleDagWorkflow(
        name: String,
        prompt: String,
        hostId: String? = null,
        cwd: String? = null,
    ) {
        val cur = _state.value
        val targetHostId = hostId?.trim()?.takeIf { it.isNotEmpty() } ?: cur.selectedHostId ?: return
        val resolvedCwd = cwd?.trim()?.takeIf { it.isNotEmpty() }
            ?: if (targetHostId == cur.selectedHostId) {
                cur.activeCwd
            } else {
                cur.projects.firstOrNull { it.hostId == targetHostId }?.directories?.firstOrNull()
                    ?: cur.detailForHost(targetHostId)?.discoveredProjects?.firstOrNull()?.path
                    ?: cur.detailForHost(targetHostId)?.workspaces?.firstOrNull()?.cwd
                    ?: "~"
            }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val step = DagStepSpec(
                    stepId = "step_1",
                    name = name.trim(),
                    dependsOn = emptyList(),
                    promptTemplate = prompt.trim(),
                    provider = OrbitFfiTypeBridge.toProviderKind(cur.composer.provider),
                    model = cur.composer.model,
                    isolatedWorktree = false,
                    retryCount = 0u,
                    timeoutSecs = 900uL,
                )
                core?.startWorkflow(
                    StartDagWorkflowRequest(
                        hostId = targetHostId,
                        name = name.trim(),
                        cwd = resolvedCwd,
                        steps = listOf(step),
                        defaultProvider = OrbitFfiTypeBridge.toProviderKind(cur.composer.provider),
                        defaultMode = OrbitFfiTypeBridge.toSessionMode(cur.composer.mode),
                        maxConcurrency = 1u,
                    )
                )
                refreshAutomations(targetHostId)
                postToast("Workflow launched")
            } catch (t: Throwable) {
                postToast(extractErrorMessage(t, "Failed to launch workflow"))
            }
        }
    }

    fun refreshPermissionRulesAndGuardian() {
        val cur = _state.value
        val hostId = cur.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            val rules = runCatching { core?.listPermissionRules(hostId, cur.activeCwd) }.getOrNull().orEmpty()
            val guardian = runCatching { core?.getGuardianConfig(hostId) }.getOrNull()
            _state.update { it.copy(permissionRules = rules, guardianSnapshot = guardian) }
        }
    }

    fun upsertPermissionRule(rule: UpsertPermissionRuleInput) {
        val hostId = _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.upsertPermissionRule(hostId, rule) }
                .onSuccess {
                    refreshPermissionRulesAndGuardian()
                    postToast("Rule saved")
                }
                .onFailure { t -> postToast(extractErrorMessage(t, "Failed to save rule")) }
        }
    }

    fun deletePermissionRule(ruleId: String) {
        val hostId = _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.deletePermissionRule(hostId, ruleId) }
                .onSuccess {
                    refreshPermissionRulesAndGuardian()
                    postToast("Rule removed")
                }
                .onFailure { t -> postToast(extractErrorMessage(t, "Failed to remove rule")) }
        }
    }

    fun updateGuardianConfig(config: GuardianPolicyConfig) {
        val hostId = _state.value.selectedHostId ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.updateGuardianConfig(hostId, config) }
                .onSuccess { snap ->
                    guardianAuditCache.remove(hostId)
                    _state.update { it.copy(guardianSnapshot = snap) }
                    postToast("Guardian policy updated")
                }
                .onFailure { t -> postToast(extractErrorMessage(t, "Failed to update Guardian policy")) }
        }
    }

    // --- Personal Router & Fleet Mesh ---

    fun refreshRouterAndMesh(requestedHost: String? = null) {
        _state.update { it.copy(isLoadingRouterMesh = true) }
        viewModelScope.launch(Dispatchers.IO) {
            val activeCore = core ?: run {
                _state.update { it.copy(isLoadingRouterMesh = false) }
                return@launch
            }
            val routerHosts = runCatching { activeCore.discoverFleetRouterHosts() }.getOrDefault(emptyList())
            val primaryHostId = requestedHost ?: routerHosts.firstOrNull { it.routerEnabled && it.online }?.hostId
                ?: _state.value.selectedHostId
                ?: routerHosts.firstOrNull()?.hostId
            val routerStatus = primaryHostId?.let { hid ->
                runCatching { activeCore.getRouterConfig(hid) }.getOrNull()
            }
            val mesh = runCatching { activeCore.getFleetMeshSnapshot() }.getOrDefault(emptyMap())
            _state.update {
                it.copy(
                    routerHosts = routerHosts,
                    routerStatus = routerStatus,
                    fleetMeshSnapshot = mesh,
                    isLoadingRouterMesh = false,
                )
            }
        }
    }

    fun updatePersonalRouterConfig(
        hostId: String,
        config: PersonalRouterConfig,
        activate: Boolean,
    ) {
        _state.update { it.copy(isLoadingRouterMesh = true) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val snap = core?.updateRouterConfig(hostId, config, null, activate)
                _state.update { it.copy(routerStatus = snap ?: it.routerStatus, isLoadingRouterMesh = false) }
                refreshRouterAndMesh()
                postToast(if (config.enabled) "Personal Router updated" else "Personal Router paused")
            } catch (t: Throwable) {
                _state.update { it.copy(isLoadingRouterMesh = false) }
                postToast(extractErrorMessage(t, "Failed to update Personal Router"))
            }
        }
    }

    fun toggleMeshPeer(hostId: String, registrationId: String, label: String?, enabled: Boolean) {
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { core?.updateMeshPeer(hostId, registrationId, label, enabled) }
                .onSuccess {
                    refreshRouterAndMesh()
                    postToast(if (enabled) "Mesh peer enabled" else "Mesh peer disabled")
                }
                .onFailure { t -> postToast(extractErrorMessage(t, "Failed to update mesh peer")) }
        }
    }

    // --- Global Cross-Host Search (Local FTS5 + Remote Daemons) ---

    private val searchGeneration = java.util.concurrent.atomic.AtomicLong()

    fun runGlobalSearch(query: String, includeRemote: Boolean = true) {
        val generation = searchGeneration.incrementAndGet()
        val trimmed = query.trim()
        _state.update { it.copy(globalSearchQuery = query) }
        if (trimmed.length < 2) {
            _state.update {
                it.copy(
                    globalSearchHits = emptyList(),
                    globalSearchRemoteQueried = 0u,
                    globalSearchRemoteFailed = 0u,
                    isSearchingGlobal = false,
                )
            }
            return
        }
        _state.update { it.copy(isSearchingGlobal = true, globalSearchHits = emptyList()) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val activeCore = checkNotNull(core ?: coreReady.await())
                if (includeRemote) {
                    val res = activeCore.searchMessagesRemote(
                        SearchMessagesRequest(
                            query = trimmed,
                            hostId = null,
                            agentId = null,
                            limit = 40u,
                        )
                    )
                    _state.update {
                        if (searchGeneration.get() != generation) return@update it
                        it.copy(
                            globalSearchHits = res.hits,
                            globalSearchRemoteQueried = res.remoteHostsQueried,
                            globalSearchRemoteFailed = res.remoteHostsFailed,
                            isSearchingGlobal = false,
                        )
                    }
                } else {
                    val localHits = activeCore.searchMessages(trimmed, 40u).map { h ->
                        ConversationSearchHit(
                            hostId = h.hostId,
                            hostName = h.hostName,
                            agentId = h.agentId,
                            seq = h.seq,
                            turnId = null,
                            role = h.role,
                            title = h.title,
                            projectName = h.projectName,
                            snippet = h.snippet,
                            updatedAtRfc3339 = h.updatedAtRfc3339,
                            isRemote = false,
                            isUnloaded = false,
                        )
                    }
                    _state.update {
                        if (searchGeneration.get() != generation) return@update it
                        it.copy(
                            globalSearchHits = localHits,
                            globalSearchRemoteQueried = 0u,
                            globalSearchRemoteFailed = 0u,
                            isSearchingGlobal = false,
                        )
                    }
                }
            } catch (t: Throwable) {
                if (searchGeneration.get() != generation) return@launch
                _state.update { it.copy(isSearchingGlobal = false) }
                postToast(extractErrorMessage(t, "Search failed"))
            }
        }
    }

    override fun onCleared() {
        terminalInput.close()
        cloudSyncPollJob?.cancel()
        contextOccupancyPollJob?.cancel()
        OrbitFirebaseMessagingBridge.detachTokenListener()
        networkObserver.stop()
        runCatching { core?.close() }
        super.onCleared()
    }

    companion object {
        private const val PREFS_NAME = "orbit_android_prefs"
        private const val KEY_APPEARANCE = "appearance_mode"
        private const val KEY_DRAWER_COLLAPSED = "permanent_drawer_collapsed"
        private const val KEY_LAST_HOST_ID = "last_host_id"
        private const val KEY_LAST_CWD = "last_cwd"
        private const val KEY_PINNED_THREAD_KEYS = "pinned_thread_keys"
        private const val KEY_MIGRATED_THREAD_PREFS_V1 = "migrated_thread_prefs_v1"
        private const val KEY_DRAFT_USE_WORKTREE = "draft_use_worktree"
        private const val GUARDIAN_AUDIT_CACHE_TTL_MS = 15_000L
        private const val GUARDIAN_CONFIG_RPC_TIMEOUT_MS = 2_500L
        private val SAFE_DEEP_LINK_ID_REGEX = Regex("^[A-Za-z0-9_.:-]{1,128}$")

        const val EXTRA_PAIR_URI = "orbit_pair_uri"
        const val EXTRA_SELECT_LATEST = "orbit_select_latest"
        const val EXTRA_THEME = "orbit_theme"
        const val EXTRA_OPEN_SHEET = "orbit_open_sheet"
        const val EXTRA_DRAWER_SEARCH = "orbit_drawer_search"
        const val EXTRA_DEMO_COMPOSER = "orbit_demo_composer"
        const val EXTRA_DEMO_APPROVAL = "orbit_demo_approval"
        const val EXTRA_DEMO_QUESTION = "orbit_demo_question"
        const val EXTRA_PTY_CMD = "orbit_pty_cmd"
    }
}
