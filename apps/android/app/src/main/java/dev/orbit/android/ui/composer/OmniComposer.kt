package dev.orbit.android.ui.composer

import android.content.Context
import android.content.SharedPreferences
import android.graphics.BitmapFactory
import android.net.Uri
import android.provider.OpenableColumns
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.DrawableRes
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isMetaPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.content.FileProvider
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewModelScope
import androidx.lifecycle.viewmodel.compose.LocalViewModelStoreOwner
import dev.orbit.android.R
import dev.orbit.android.store.ComposerDraftState
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.QueuedPromptItem
import dev.orbit.android.store.StagedAttachmentItem
import dev.orbit.android.store.deleteLocalComposerDraft
import dev.orbit.android.store.loadLocalComposerDraft
import dev.orbit.android.store.saveLocalComposerDraft
import dev.orbit.android.store.sendPromptWithBehavior
import dev.orbit.android.ui.sheets.KEY_ACTIVE_TURN_SEND_BEHAVIOR
import dev.orbit.android.ui.sheets.KEY_ENTER_TO_SEND
import dev.orbit.android.ui.sheets.ORBIT_SETTINGS_PREFS_NAME
import dev.orbit.android.ui.sheets.loadSavedEnterToSend
import dev.orbit.android.ui.sheets.loadSavedSendBehaviorSlug
import dev.orbit.android.ui.theme.OrbitChromeTokens
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuActionRow
import dev.orbit.android.ui.theme.OrbitMenuOptionRow
import dev.orbit.android.ui.theme.OrbitMenuSectionHeader
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitRadius
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitHorizontalScrollDrawerArbitration
import dev.orbit.android.ui.theme.orbitSemanticFileLucideIcon
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import uniffi.orbit_ffi_uniffi.FfiActiveTurnBehavior
import uniffi.orbit_ffi_uniffi.FfiComposePromptRequest
import uniffi.orbit_ffi_uniffi.FfiComposedPrompt
import uniffi.orbit_ffi_uniffi.FfiComposerContextInput
import uniffi.orbit_ffi_uniffi.FfiComposerQuoteInput
import uniffi.orbit_ffi_uniffi.FfiGoalRunRecord
import uniffi.orbit_ffi_uniffi.FfiHostDetail
import uniffi.orbit_ffi_uniffi.FfiMentionCandidate
import uniffi.orbit_ffi_uniffi.FfiProviderKind
import uniffi.orbit_ffi_uniffi.FfiSessionMode
import uniffi.orbit_ffi_uniffi.FfiSlashCommand
import uniffi.orbit_ffi_uniffi.FfiSlashDirective
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

private const val LOCAL_DRAFT_SCHEMA_VERSION = 1
private const val LOCAL_DRAFT_SAVE_DEBOUNCE_MS = 350L
private const val LOCAL_DRAFT_TTL_MS = 30L * 24L * 60L * 60L * 1000L
private const val LOCAL_DRAFT_MAX_TEXT_BYTES = 64 * 1024
private const val MAX_QUEUED_IMAGE_THUMBS = 3
// Matches `orbit-daemon/src/attachments.rs` (`MAX_ATTACHMENT_BYTES = 25 * 1024 * 1024`).
private const val MAX_ATTACHMENT_MB = 25
private const val MAX_ATTACHMENT_BYTES = MAX_ATTACHMENT_MB * 1024 * 1024
private const val ATTACHMENT_READ_BUFFER_BYTES = 8 * 1024

@Immutable
private data class ComposerStoreSlice(
    val selectedHostId: String? = null,
    val selectedAgentId: String? = null,
    val isPersonalRouter: Boolean = false,
    val isAwaitingPermission: Boolean = false,
    val supportsSafeQueueFlush: Boolean? = null,
    val activeProvider: FfiProviderKind? = null,
    val goalRuns: List<FfiGoalRunRecord>? = null,
    val tailTurnKey: String = "",
    val turnCount: Int = 0,
    val dismissedGoalIds: List<String> = emptyList(),
)

private fun OrbitUiState.toComposerStoreSlice(): ComposerStoreSlice {
    val host = selectedHost
    val agent = activeAgent
    val stage = agentStage
    val turns = stage?.turns
    return ComposerStoreSlice(
        selectedHostId = selectedHostId,
        selectedAgentId = selectedAgentId,
        isPersonalRouter = agent?.isPersonalRouter == true,
        isAwaitingPermission = agent?.isAwaitingPermission == true ||
            stage?.pendingPermissions?.isNotEmpty() == true ||
            stage?.pendingQuestions?.isNotEmpty() == true,
        supportsSafeQueueFlush = host?.let { (!it.supportsServerQueue) || it.supportsSafeQueueFlush },
        activeProvider = agent?.provider,
        goalRuns = hostDetail?.goalRuns,
        tailTurnKey = turns?.lastOrNull()?.key.orEmpty(),
        turnCount = turns?.size ?: 0,
        dismissedGoalIds = dismissedGoalIds,
    )
}

private fun snapshotComposerStoreSlice(store: OrbitAndroidStore): ComposerStoreSlice =
    store.state.value.toComposerStoreSlice()

private fun composerStoreSliceFlow(store: OrbitAndroidStore): Flow<ComposerStoreSlice> =
    store.state
        .map { it.toComposerStoreSlice() }
        .distinctUntilChanged()

private fun snapshotStoreUi(store: OrbitAndroidStore): OrbitUiState =
    store.state.value

@Composable
private fun localizedSessionModeLabel(mode: FfiSessionMode): String = when (mode) {
    FfiSessionMode.Default, FfiSessionMode.Plan -> stringResource(R.string.composer_perm_always_ask)
    FfiSessionMode.Auto -> stringResource(R.string.composer_perm_auto)
    FfiSessionMode.AcceptEdits -> stringResource(R.string.composer_perm_accept_edits)
    FfiSessionMode.FullAccess -> stringResource(R.string.composer_perm_full_access)
    is FfiSessionMode.Custom -> mode.name
}

private inline fun <T> runSuspendCatching(block: () -> T): Result<T> = try {
    Result.success(block())
} catch (ce: CancellationException) {
    throw ce
} catch (t: Throwable) {
    Result.failure(t)
}

private fun parseSavedSendBehavior(context: Context): FfiActiveTurnBehavior =
    when (loadSavedSendBehaviorSlug(context)) {
        "steer" -> FfiActiveTurnBehavior.STEER
        else -> FfiActiveTurnBehavior.QUEUE
    }

private fun decodeDownsampledThumbnail(bytes: ByteArray, maxSidePx: Int): ImageBitmap? =
    runCatching {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return@runCatching null
        var sampleSize = 1
        val largest = maxOf(bounds.outWidth, bounds.outHeight)
        while (largest / (sampleSize * 2) >= maxSidePx) {
            sampleSize *= 2
        }
        val opts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)?.asImageBitmap()
    }.getOrNull()

@Composable
private fun rememberDownsampledImageBitmap(
    itemId: String,
    previewBytes: ByteArray?,
    targetPx: Int,
): ImageBitmap? {
    val bitmapState = produceState<ImageBitmap?>(
        initialValue = null,
        key1 = itemId,
        key2 = previewBytes,
        key3 = targetPx,
    ) {
        val bytes = previewBytes
        if (bytes == null || bytes.isEmpty()) {
            value = null
            return@produceState
        }
        value = withContext(Dispatchers.IO) {
            decodeDownsampledThumbnail(bytes, targetPx)
        }
    }
    return bitmapState.value
}

/**
 * Tracks scopes already hydrated from local SQLite during the current process lifetime so
 * cross-device remote draft-clear sync (PR #136) can never be resurrected when switching sessions.
 */
private object LocalComposerDraftHydrationGate {
    val hydratedKeys: MutableSet<String> = ConcurrentHashMap.newKeySet()
}

private sealed class ParsedLocalDraft {
    data class Valid(val text: String) : ParsedLocalDraft()
    data object ExpiredOrInvalid : ParsedLocalDraft()
}

private fun localComposerDraftKey(
    hostId: String?,
    agentId: String?,
    isNewSession: Boolean,
): String? {
    val cleanHost = hostId?.trim().orEmpty()
    if (cleanHost.isEmpty()) return null
    val cleanAgent = if (isNewSession) "" else agentId?.trim().orEmpty()
    return if (cleanAgent.isNotEmpty()) "$cleanHost::$cleanAgent" else "draft::$cleanHost"
}

private fun truncateUtf8Bytes(text: String, maxBytes: Int): String {
    val rawBytes = text.toByteArray(Charsets.UTF_8)
    if (rawBytes.size <= maxBytes) return text
    var byteCount = 0
    var endIndex = 0
    var i = 0
    while (i < text.length) {
        val cp = text.codePointAt(i)
        val charLen = Character.charCount(cp)
        val utf8Len = when {
            cp <= 0x7F -> 1
            cp <= 0x7FF -> 2
            cp <= 0xFFFF -> 3
            else -> 4
        }
        if (byteCount + utf8Len > maxBytes) break
        byteCount += utf8Len
        i += charLen
        endIndex = i
    }
    return text.substring(0, endIndex)
}

private fun encodeLocalDraftEnvelope(text: String, nowMs: Long): String {
    val bounded = truncateUtf8Bytes(text, LOCAL_DRAFT_MAX_TEXT_BYTES)
    return JSONObject()
        .put("v", LOCAL_DRAFT_SCHEMA_VERSION)
        .put("text", bounded)
        .put("updatedAt", nowMs)
        .toString()
}

private fun decodeLocalDraftEnvelope(rawJson: String, nowMs: Long): ParsedLocalDraft {
    val parsed = runCatching { JSONObject(rawJson) }.getOrNull()
        ?: return ParsedLocalDraft.ExpiredOrInvalid
    val version = parsed.optInt("v", -1)
    if (version != LOCAL_DRAFT_SCHEMA_VERSION) {
        return ParsedLocalDraft.ExpiredOrInvalid
    }
    val updatedAt = parsed.optLong("updatedAt", 0L)
    if (updatedAt <= 0L || (nowMs - updatedAt) > LOCAL_DRAFT_TTL_MS) {
        return ParsedLocalDraft.ExpiredOrInvalid
    }
    val text = parsed.optString("text", "")
    if (text.isEmpty()) {
        return ParsedLocalDraft.ExpiredOrInvalid
    }
    return ParsedLocalDraft.Valid(truncateUtf8Bytes(text, LOCAL_DRAFT_MAX_TEXT_BYTES))
}

@Composable
internal fun rememberOrbitStore(explicit: OrbitAndroidStore? = null): OrbitAndroidStore? {
    if (explicit != null) return explicit
    val owner = LocalViewModelStoreOwner.current
    return remember(owner) {
        owner?.let {
            runCatching { ViewModelProvider(it)[OrbitAndroidStore::class.java] }.getOrNull()
        }
    }
}

private sealed class AutocompleteTrigger {
    data class Slash(val range: IntRange, val query: String) : AutocompleteTrigger()
    data class Mention(val range: IntRange, val query: String) : AutocompleteTrigger()
}

private val SLASH_TRIGGER_REGEX = Regex("""^\s*(/[^\s/]*)$""")
private val MENTION_TRIGGER_REGEX = Regex("""(?:^|\s)(@[^\s]*)$""")

private fun detectAutocompleteTrigger(
    text: String,
    hasActiveSlashDirective: Boolean,
): AutocompleteTrigger? {
    val atMatch = MENTION_TRIGGER_REGEX.find(text)
    val slashMatch = if (!hasActiveSlashDirective) SLASH_TRIGGER_REGEX.find(text) else null

    val atGroup = atMatch?.groups?.get(1)
    val slashGroup = slashMatch?.groups?.get(1)

    return when {
        atGroup != null && slashGroup != null -> {
            if (atGroup.range.first >= slashGroup.range.first) {
                AutocompleteTrigger.Mention(atGroup.range, atGroup.value.drop(1))
            } else {
                AutocompleteTrigger.Slash(slashGroup.range, slashGroup.value.drop(1))
            }
        }
        atGroup != null -> AutocompleteTrigger.Mention(atGroup.range, atGroup.value.drop(1))
        slashGroup != null -> AutocompleteTrigger.Slash(slashGroup.range, slashGroup.value.drop(1))
        else -> null
    }
}

@DrawableRes
private fun slashCommandLucideIcon(id: String): Int = when (id) {
    "plan" -> OrbitLucideIcons.ListTodo
    "review" -> OrbitLucideIcons.FileSearch
    "diff" -> OrbitLucideIcons.FileDiff
    "compact" -> OrbitLucideIcons.FoldVertical
    "btw" -> OrbitLucideIcons.MessageSquareText
    "fast" -> OrbitLucideIcons.Zap
    "fork" -> OrbitLucideIcons.GitFork
    "auto" -> OrbitLucideIcons.Sparkles
    "automations" -> OrbitLucideIcons.AlarmClock
    "board" -> OrbitLucideIcons.Layers
    "archived" -> OrbitLucideIcons.Archive
    "export" -> OrbitLucideIcons.Download
    "supervised", "ask" -> OrbitLucideIcons.Shield
    "edits" -> OrbitLucideIcons.FilePenLine
    "full" -> OrbitLucideIcons.ShieldOff
    "terminal" -> OrbitLucideIcons.Terminal
    "new" -> OrbitLucideIcons.SquarePen
    "settings" -> OrbitLucideIcons.Settings
    "goal" -> OrbitLucideIcons.Target
    else -> OrbitLucideIcons.Terminal
}

@DrawableRes
private fun permissionModeLucideIcon(mode: FfiSessionMode): Int = when (mode) {
    FfiSessionMode.Auto -> OrbitLucideIcons.ShieldCheck
    FfiSessionMode.AcceptEdits -> OrbitLucideIcons.FilePenLine
    FfiSessionMode.FullAccess -> OrbitLucideIcons.ShieldOff
    else -> OrbitLucideIcons.Shield
}

private fun parseSlashDirectiveForCompose(raw: String?): FfiSlashDirective? =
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

private fun composePromptForBehavior(
    store: OrbitAndroidStore,
    hostId: String,
    activeCwd: String,
    provider: FfiProviderKind,
    ui: OrbitUiState?,
    draft: ComposerDraftState,
): FfiComposedPrompt? {
    val coreInstance = store.core ?: return null
    val contexts = mutableListOf<FfiComposerContextInput>()
    val seenFiles = linkedSetOf<String>()
    var hasWorkingDiff = draft.includeGitDiff
    var hasStagedDiff = draft.includeStagedDiff
    var hasTerminal = draft.includeTerminal

    draft.inlineMentions.forEach { mention ->
        if (!draft.text.contains(mention.token)) return@forEach
        when (mention.kind) {
            "file" -> mention.path?.let { p ->
                if (seenFiles.add(p)) contexts += FfiComposerContextInput.WorkspaceFile(p)
            }
            "git_diff" -> if (mention.staged) hasStagedDiff = true else hasWorkingDiff = true
            "terminal" -> hasTerminal = true
        }
    }

    draft.mentionedFiles.forEach { path ->
        if (seenFiles.add(path)) {
            contexts += FfiComposerContextInput.WorkspaceFile(path)
        }
    }

    draft.stagedAttachments.forEach { att ->
        contexts += if (att.isImage) {
            FfiComposerContextInput.Image(path = att.path, filename = att.filename)
        } else {
            FfiComposerContextInput.StagedFile(path = att.path, filename = att.filename)
        }
    }

    val gitReview = ui?.gitReview
    val gitStagedMode = ui?.gitStagedMode == true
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
        val scr = ui?.terminalScreen ?: runCatching { coreInstance.terminalScreen(hostId) }.getOrNull()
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
    draft.quotedSnippets.forEach { q ->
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
        coreInstance.composePrompt(
            FfiComposePromptRequest(
                provider = provider,
                rawText = draft.text,
                explicitDirective = parseSlashDirectiveForCompose(draft.activeSlashCommand),
                hostId = hostId,
                cwd = activeCwd,
                contexts = contexts,
                quotes = quotes,
                pastes = emptyList(),
            )
        )
    }.getOrNull()
}

private sealed class ReadUriOutcome {
    class Success(
        val filename: String,
        val mimeType: String?,
        val bytes: ByteArray,
    ) : ReadUriOutcome()

    data object TooLarge : ReadUriOutcome()
    data object Failed : ReadUriOutcome()
}

private fun readBoundedBytes(
    stream: InputStream,
    maxBytes: Int = MAX_ATTACHMENT_BYTES,
): ByteArray? {
    val buffer = ByteArray(ATTACHMENT_READ_BUFFER_BYTES)
    val out = ByteArrayOutputStream()
    var total = 0
    while (true) {
        val read = stream.read(buffer)
        if (read < 0) break
        total += read
        if (total > maxBytes) {
            return null
        }
        out.write(buffer, 0, read)
    }
    return out.toByteArray()
}

private fun readAttachmentFromUri(
    context: Context,
    uri: Uri,
    fallbackName: String,
): ReadUriOutcome {
    val cr = context.contentResolver
    var displayName: String? = null
    var reportedSize: Long? = null
    runCatching {
        cr.query(
            uri,
            arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
            null,
            null,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (nameIdx >= 0 && !cursor.isNull(nameIdx)) {
                    displayName = cursor.getString(nameIdx)
                }
                val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) {
                    reportedSize = cursor.getLong(sizeIdx)
                }
            }
        }
    }
    if ((reportedSize ?: 0L) > MAX_ATTACHMENT_BYTES.toLong()) {
        return ReadUriOutcome.TooLarge
    }
    val stream = runCatching { cr.openInputStream(uri) }.getOrNull() ?: return ReadUriOutcome.Failed
    val bytes = try {
        stream.use { readBoundedBytes(it, MAX_ATTACHMENT_BYTES) }
    } catch (_: Throwable) {
        return ReadUriOutcome.Failed
    } ?: return ReadUriOutcome.TooLarge
    val resolvedName = displayName?.takeIf { it.isNotBlank() }
        ?: uri.lastPathSegment?.substringAfterLast('/')?.takeIf { it.isNotBlank() }
        ?: fallbackName
    val mime = cr.getType(uri)
    return ReadUriOutcome.Success(filename = resolvedName, mimeType = mime, bytes = bytes)
}

@Composable
fun OmniComposer(
    draft: ComposerDraftState,
    workspaceFiles: List<String>,
    queuedPrompts: List<QueuedPromptItem>,
    hostDetail: FfiHostDetail?,
    activeCwd: String,
    isNewSession: Boolean,
    isAgentRunning: Boolean,
    hasHost: Boolean,
    onTextChange: (String) -> Unit,
    onVoiceNavigate: (VoiceNavigation) -> Unit,
    onSend: () -> Unit,
    onQueue: () -> Unit,
    onInterrupt: () -> Unit,
    onOpenContextPicker: () -> Unit,
    onOpenModelSelector: () -> Unit,
    onSelectMode: (FfiSessionMode) -> Unit,
    onToggleFastMode: () -> Unit = {},
    onRequestRefreshFiles: () -> Unit,
    onAddFileMention: (String) -> Unit,
    onRemoveFileMention: (String) -> Unit,
    onAttachGitDiff: () -> Unit,
    onToggleGitDiff: () -> Unit,
    onAttachStagedDiff: () -> Unit,
    onToggleStagedDiff: () -> Unit,
    onAttachTerminal: () -> Unit,
    onToggleTerminal: () -> Unit,
    onSelectSlash: (String) -> Unit,
    onClearSlash: () -> Unit,
    onRemoveQuotedSnippet: (String) -> Unit,
    onEditQueuedPrompt: (String) -> Unit,
    onSendQueuedPromptNow: (String) -> Unit,
    onRemoveQueuedPrompt: (String) -> Unit,
    onAttachImageBytes: (filename: String, mimeType: String?, bytes: ByteArray) -> Unit = { _, _, _ -> },
    onAttachFileBytes: (filename: String, mimeType: String?, bytes: ByteArray) -> Unit = { _, _, _ -> },
    onRemoveStagedAttachment: (String) -> Unit = {},
    onRegisterInlineMention: (token: String, kind: String, path: String?, staged: Boolean, label: String) -> Unit = { _, _, _, _, _ -> },
    slashCommands: List<FfiSlashCommand> = emptyList(),
    onFilterSlashCommands: suspend (String) -> List<FfiSlashCommand> = { emptyList() },
    onRankMentions: suspend (String) -> List<FfiMentionCandidate> = { emptyList() },
    onExecuteSlashCommand: (FfiSlashCommand) -> Unit = {},
    isForegroundModalActive: Boolean = false,
    modifier: Modifier = Modifier,
    store: OrbitAndroidStore? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    val resolvedStore = rememberOrbitStore(store)
    val storeSlice = if (resolvedStore != null) {
        val initialSlice = remember(resolvedStore) {
            snapshotComposerStoreSlice(resolvedStore)
        }
        remember(resolvedStore) {
            composerStoreSliceFlow(resolvedStore)
        }.collectAsStateWithLifecycle(initialValue = initialSlice).value
    } else {
        null
    }

    val fallbackHost = hostDetail?.host
    val activeHostId = storeSlice?.selectedHostId ?: fallbackHost?.hostId
    val activeAgentId = if (isNewSession) null else storeSlice?.selectedAgentId
    val isPersonalAgent = !isNewSession && (storeSlice?.isPersonalRouter == true)
    val isAwaitingPermission = !isNewSession && (storeSlice?.isAwaitingPermission == true)
    val isAgentBusy = !isNewSession && (isAgentRunning || isAwaitingPermission)
    val supportsSafeQueueFlush = storeSlice?.supportsSafeQueueFlush
        ?: fallbackHost?.let { (!it.supportsServerQueue) || it.supportsSafeQueueFlush }
        ?: true
    val goalRuns = storeSlice?.goalRuns ?: hostDetail?.goalRuns.orEmpty()
    val tailTurnKey = storeSlice?.tailTurnKey.orEmpty()
    val turnCount = storeSlice?.turnCount ?: 0
    val dismissedGoalIds = storeSlice?.dismissedGoalIds.orEmpty()

    val draftKey = localComposerDraftKey(activeHostId, activeAgentId, isNewSession)
    val latestDraftText by rememberUpdatedState(draft.text)
    val latestOnTextChange by rememberUpdatedState(onTextChange)
    val latestActiveHostId by rememberUpdatedState(activeHostId)
    val latestActiveAgentId by rememberUpdatedState(activeAgentId)

    var listening by remember { mutableStateOf(false) }
    var plusMenuExpanded by remember { mutableStateOf(false) }
    var modeMenuExpanded by remember { mutableStateOf(false) }
    var pendingCameraFile by remember { mutableStateOf<File?>(null) }
    // Read persisted Default Send Behavior While Running (`P1-1`) and live-sync preference updates.
    var activeDeliveryBehavior by remember(activeHostId, activeAgentId) {
        mutableStateOf(parseSavedSendBehavior(context))
    }
    var enterToSend by remember(context) {
        mutableStateOf(loadSavedEnterToSend(context))
    }
    DisposableEffect(context, activeHostId, activeAgentId) {
        val prefs = context.getSharedPreferences(ORBIT_SETTINGS_PREFS_NAME, Context.MODE_PRIVATE)
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            when (key) {
                KEY_ACTIVE_TURN_SEND_BEHAVIOR -> {
                    activeDeliveryBehavior = parseSavedSendBehavior(context)
                }
                KEY_ENTER_TO_SEND -> {
                    enterToSend = loadSavedEnterToSend(context)
                }
            }
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose {
            prefs.unregisterOnSharedPreferenceChangeListener(listener)
        }
    }
    var isDispatchingBehavior by remember { mutableStateOf(false) }

    // Local Scoped SQLite Draft Hydration & 350ms Debounced Persistence (H-24)
    // Coexists cleanly with PR #136 real-time cross-device draft-clear sync.
    var localDraftHydrated by remember(draftKey) { mutableStateOf(false) }
    val scopedHydratedRef = remember(draftKey) { AtomicBoolean(false) }
    val scopedTextRef = remember(draftKey) { AtomicReference(draft.text) }
    SideEffect {
        scopedTextRef.set(draft.text)
    }

    LaunchedEffect(resolvedStore, draftKey) {
        if (resolvedStore == null || draftKey == null) {
            scopedHydratedRef.set(true)
            localDraftHydrated = true
            return@LaunchedEffect
        }
        val firstVisitInProcess = LocalComposerDraftHydrationGate.hydratedKeys.add(draftKey)
        if (firstVisitInProcess && scopedTextRef.get().isEmpty()) {
            val raw = try {
                runSuspendCatching { resolvedStore.loadLocalComposerDraft(draftKey) }.getOrNull()
            } catch (ce: CancellationException) {
                LocalComposerDraftHydrationGate.hydratedKeys.remove(draftKey)
                throw ce
            }
            if (!raw.isNullOrBlank()) {
                when (val parsed = decodeLocalDraftEnvelope(raw, System.currentTimeMillis())) {
                    is ParsedLocalDraft.Valid -> {
                        if (scopedTextRef.get().isEmpty()) {
                            scopedTextRef.set(parsed.text)
                            latestOnTextChange(parsed.text)
                        }
                    }
                    ParsedLocalDraft.ExpiredOrInvalid -> {
                        runSuspendCatching { resolvedStore.deleteLocalComposerDraft(draftKey) }
                    }
                }
            }
        }
        scopedHydratedRef.set(true)
        localDraftHydrated = true
    }

    LaunchedEffect(resolvedStore, draftKey, draft.text, localDraftHydrated) {
        if (resolvedStore == null || draftKey == null || !localDraftHydrated) return@LaunchedEffect
        val snapshot = draft.text
        if (snapshot.isEmpty()) {
            runSuspendCatching { resolvedStore.deleteLocalComposerDraft(draftKey) }
        } else {
            delay(LOCAL_DRAFT_SAVE_DEBOUNCE_MS)
            val json = encodeLocalDraftEnvelope(snapshot, System.currentTimeMillis())
            runSuspendCatching { resolvedStore.saveLocalComposerDraft(draftKey, json) }
        }
    }

    DisposableEffect(resolvedStore, draftKey) {
        onDispose {
            val s = resolvedStore ?: return@onDispose
            val key = draftKey ?: return@onDispose
            if (!scopedHydratedRef.get()) return@onDispose
            val textSnapshot = scopedTextRef.get()
            s.viewModelScope.launch(Dispatchers.IO) {
                if (textSnapshot.isEmpty()) {
                    runSuspendCatching { s.deleteLocalComposerDraft(key) }
                } else {
                    val json = encodeLocalDraftEnvelope(textSnapshot, System.currentTimeMillis())
                    runSuspendCatching { s.saveLocalComposerDraft(key, json) }
                }
            }
        }
    }

    val photoPickerLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.PickVisualMedia(),
    ) { uri ->
        if (uri == null) return@rememberLauncherForActivityResult
        scope.launch {
            when (
                val res = withContext(Dispatchers.IO) {
                    readAttachmentFromUri(context, uri, "photo.jpg")
                }
            ) {
                is ReadUriOutcome.Success -> onAttachImageBytes(res.filename, res.mimeType, res.bytes)
                ReadUriOutcome.TooLarge ->
                    resolvedStore?.showToast("Attachment exceeds $MAX_ATTACHMENT_MB MB limit")
                ReadUriOutcome.Failed -> Unit
            }
        }
    }

    val cameraLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.TakePicture(),
    ) { saved ->
        val file = pendingCameraFile
        pendingCameraFile = null
        if (!saved || file == null || !file.exists()) {
            file?.delete()
            return@rememberLauncherForActivityResult
        }
        scope.launch {
            val outcome = withContext(Dispatchers.IO) {
                try {
                    if (file.length() > MAX_ATTACHMENT_BYTES.toLong()) {
                        ReadUriOutcome.TooLarge
                    } else {
                        val bytes = file.inputStream().use { readBoundedBytes(it, MAX_ATTACHMENT_BYTES) }
                        when {
                            bytes == null -> ReadUriOutcome.TooLarge
                            bytes.isEmpty() -> ReadUriOutcome.Failed
                            else -> ReadUriOutcome.Success(file.name, "image/jpeg", bytes)
                        }
                    }
                } catch (_: Throwable) {
                    ReadUriOutcome.Failed
                } finally {
                    file.delete()
                }
            }
            when (outcome) {
                is ReadUriOutcome.Success -> onAttachImageBytes(outcome.filename, outcome.mimeType, outcome.bytes)
                ReadUriOutcome.TooLarge ->
                    resolvedStore?.showToast("Attachment exceeds $MAX_ATTACHMENT_MB MB limit")
                ReadUriOutcome.Failed -> Unit
            }
        }
    }

    val filePickerLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.OpenDocument(),
    ) { uri ->
        if (uri == null) return@rememberLauncherForActivityResult
        scope.launch {
            when (
                val res = withContext(Dispatchers.IO) {
                    readAttachmentFromUri(context, uri, "attachment.txt")
                }
            ) {
                is ReadUriOutcome.Success -> {
                    val isImage = res.mimeType?.startsWith("image/") == true
                    if (isImage) {
                        onAttachImageBytes(res.filename, res.mimeType, res.bytes)
                    } else {
                        onAttachFileBytes(res.filename, res.mimeType, res.bytes)
                    }
                }
                ReadUriOutcome.TooLarge ->
                    resolvedStore?.showToast("Attachment exceeds $MAX_ATTACHMENT_MB MB limit")
                ReadUriOutcome.Failed -> Unit
            }
        }
    }

    val catalog = remember(hostDetail, draft.provider) {
        OrbitFormatters.catalogFor(hostDetail, draft.provider)
    }
    val activeModelSpec = remember(catalog, draft.model) {
        val targetId = draft.model ?: catalog.configuredDefaultModel
        catalog.models.firstOrNull { it.id == targetId }
            ?: catalog.models.firstOrNull { it.isDefault }
            ?: catalog.models.firstOrNull()
    }
    // Strict Desktop/HarmonyOS Fast Mode visibility gate (H-27: hidden for Gemini/Antigravity & unsupported models)
    val supportsFastMode = remember(draft.provider, activeModelSpec) {
        modelSupportsFastMode(draft.provider, activeModelSpec)
    }

    val trigger = remember(draft.text, draft.activeSlashCommand) {
        detectAutocompleteTrigger(
            text = draft.text,
            hasActiveSlashDirective = draft.activeSlashCommand != null,
        )
    }

    var filteredSlashCommands by remember { mutableStateOf<List<FfiSlashCommand>>(emptyList()) }
    LaunchedEffect(trigger, slashCommands, supportsFastMode) {
        if (trigger is AutocompleteTrigger.Slash) {
            val rawList = if (trigger.query.isEmpty()) {
                slashCommands
            } else {
                delay(40)
                onFilterSlashCommands(trigger.query)
            }
            filteredSlashCommands = (
                if (supportsFastMode) {
                    rawList
                } else {
                    rawList.filterNot {
                        it.id.equals("fast", ignoreCase = true) ||
                            it.command.equals("/fast", ignoreCase = true)
                    }
                }
            ).distinctBy { it.id }
        } else {
            filteredSlashCommands = emptyList()
        }
    }

    var rankedMentionCandidates by remember { mutableStateOf<List<FfiMentionCandidate>>(emptyList()) }
    LaunchedEffect(trigger, workspaceFiles, activeCwd) {
        if (trigger is AutocompleteTrigger.Mention) {
            if (trigger.query.isNotEmpty()) {
                delay(50)
            }
            rankedMentionCandidates = onRankMentions(trigger.query).distinctBy { it.key }
        } else {
            rankedMentionCandidates = emptyList()
        }
    }

    fun dispatchBusyWithBehavior(requestedBehavior: FfiActiveTurnBehavior) {
        if (!draft.canSend) return
        val effectiveBehavior = if (isAwaitingPermission) {
            FfiActiveTurnBehavior.QUEUE
        } else {
            requestedBehavior
        }

        if (effectiveBehavior == FfiActiveTurnBehavior.QUEUE) {
            onQueue()
            val s = resolvedStore
            val key = draftKey
            if (s != null && key != null) {
                scope.launch { runSuspendCatching { s.deleteLocalComposerDraft(key) } }
            }
            return
        }

        val s = resolvedStore
        val hostIdSnapshot = activeHostId
        val agentIdSnapshot = activeAgentId
        if (s == null || hostIdSnapshot.isNullOrBlank() || agentIdSnapshot.isNullOrBlank() || isNewSession) {
            onQueue()
            return
        }
        if (isDispatchingBehavior) return
        isDispatchingBehavior = true

        val draftSnapshot = draft
        val cwdSnapshot = activeCwd
        val providerSnapshot = (if (isNewSession) null else storeSlice?.activeProvider) ?: draft.provider
        val uiSnapshot = snapshotStoreUi(s)
        val keySnapshot = draftKey

        scope.launch {
            try {
                val composed = withContext(Dispatchers.IO) {
                    composePromptForBehavior(
                        store = s,
                        hostId = hostIdSnapshot,
                        activeCwd = cwdSnapshot,
                        provider = providerSnapshot,
                        ui = uiSnapshot,
                        draft = draftSnapshot,
                    )
                }

                if (composed != null && (
                        composed.isBtw ||
                            composed.fastModeAction != null ||
                            composed.isFork ||
                            composed.isCompact
                        )
                ) {
                    onSend()
                    return@launch
                }

                val wirePrompt = composed?.wirePrompt?.takeIf { it.isNotBlank() }
                    ?: draftSnapshot.text.trim()
                val displayPrompt = composed?.displayPrompt?.takeIf { it.isNotBlank() }
                    ?: draftSnapshot.text.trim()
                val badges = composed?.badges.orEmpty()
                if (wirePrompt.isBlank()) return@launch

                val outcome = s.sendPromptWithBehavior(
                    hostId = hostIdSnapshot,
                    agentId = agentIdSnapshot,
                    prompt = wirePrompt,
                    displayPrompt = displayPrompt,
                    badges = badges,
                    behavior = effectiveBehavior,
                )

                when (outcome) {
                    is OrbitScopedOutcome.Success -> {
                        // Clear staged draft, attachments, mentions, quotes, and slash directive ONLY on Success (`P2-5`)
                        if (latestActiveHostId == hostIdSnapshot && latestActiveAgentId == agentIdSnapshot) {
                            if (latestDraftText == draftSnapshot.text) {
                                latestOnTextChange("")
                            }
                            if (draftSnapshot.activeSlashCommand != null) onClearSlash()
                            draftSnapshot.stagedAttachments.forEach { onRemoveStagedAttachment(it.id) }
                            draftSnapshot.mentionedFiles.forEach { onRemoveFileMention(it) }
                            if (draftSnapshot.includeGitDiff) onToggleGitDiff()
                            if (draftSnapshot.includeStagedDiff) onToggleStagedDiff()
                            if (draftSnapshot.includeTerminal) onToggleTerminal()
                            draftSnapshot.quotedSnippets.forEach { onRemoveQuotedSnippet(it.id) }
                        }
                        if (keySnapshot != null) {
                            runSuspendCatching { s.deleteLocalComposerDraft(keySnapshot) }
                        }
                        s.showToast(context.getString(R.string.composer_delivery_steering_toast))
                    }
                    is OrbitScopedOutcome.Failure -> {
                        s.showToast(outcome.message)
                    }
                    OrbitScopedOutcome.Stale -> Unit
                }
            } finally {
                isDispatchingBehavior = false
            }
        }
    }

    val modelLabel = remember(catalog, draft.model) {
        val raw = OrbitFormatters.modelLabel(catalog, draft.model)
        if (draft.provider == FfiProviderKind.CLAUDE_CODE) {
            raw.removePrefix("Claude ").trim().ifEmpty { raw }
        } else {
            raw
        }
    }
    val effortTag = draft.effort?.let { localizedEffortLabel(it, compact = true) }
    val normalizedMode = OrbitFormatters.normalizeSessionMode(draft.mode)
    val localizedModeLabel = localizedSessionModeLabel(normalizedMode)
    val terminalLabel = stringResource(R.string.nav_terminal)
    val uniqueStagedAttachments = remember(draft.stagedAttachments) {
        draft.stagedAttachments.distinctBy { it.id }
    }
    val uniqueMentionedFiles = remember(draft.mentionedFiles) {
        draft.mentionedFiles.distinct()
    }
    val uniqueQuotedSnippets = remember(draft.quotedSnippets) {
        draft.quotedSnippets.distinctBy { it.id }
    }
    val toolbarScrollState = rememberScrollState()
    val contextStripState = rememberLazyListState()
    val boundedRipple = remember { ripple(bounded = true) }

    val containerShape = RoundedCornerShape(OrbitRadius.composer)

    Column(
        modifier = modifier
            .fillMaxWidth()
            .background(Color.Transparent)
            .navigationBarsPadding()
            .then(if (isForegroundModalActive) Modifier else Modifier.imePadding())
            .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.sm),
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp),
    ) {
        // Native Floating Autocomplete Panel (`/` commands or `@` context & files)
        val hasAutocompleteItems = when (trigger) {
            is AutocompleteTrigger.Slash -> filteredSlashCommands.isNotEmpty()
            is AutocompleteTrigger.Mention -> true
            null -> false
        }

        AnimatedVisibility(
            visible = trigger != null && hasAutocompleteItems,
            enter = fadeIn(OrbitMotion.fastSpecCurrent()),
            exit = fadeOut(OrbitMotion.exitSpecCurrent()),
        ) {
            val panelShape = RoundedCornerShape(14.dp)
            Surface(
                shape = panelShape,
                color = colors.elevated,
                tonalElevation = 0.dp,
                shadowElevation = if (colors.isDark) 3.dp else 4.dp,
                border = BorderStroke(1.dp, colors.borderDefault),
                modifier = Modifier.fillMaxWidth(),
            ) {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(max = 240.dp),
                    contentPadding = PaddingValues(vertical = OrbitSpacing.xs),
                ) {
                    when (trigger) {
                        is AutocompleteTrigger.Slash -> {
                            items(
                                items = filteredSlashCommands,
                                key = { cmd -> "slash:${cmd.id}" },
                                contentType = { "slash" },
                            ) { cmd ->
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = OrbitChromeTokens.MenuMinRowHeight)
                                        .clickable(role = Role.Button) {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            val updated = draft.text
                                                .removeRange(trigger.range)
                                                .trimStart()
                                            onTextChange(updated)
                                            onExecuteSlashCommand(cmd)
                                        }
                                        .semantics(mergeDescendants = true) {}
                                        .padding(
                                            horizontal = OrbitSpacing.md,
                                            vertical = OrbitChromeTokens.MenuRowVerticalPadding,
                                        ),
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = slashCommandLucideIcon(cmd.id),
                                        contentDescription = null,
                                        tint = colors.fgSecondary,
                                        size = 15.dp,
                                    )
                                    Text(
                                        text = cmd.command,
                                        style = typography.codeMedium,
                                        color = colors.fgPrimary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.widthIn(max = 180.dp),
                                    )
                                    Text(
                                        text = cmd.description,
                                        style = typography.meta,
                                        color = colors.fgMuted,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                }
                            }
                        }

                        is AutocompleteTrigger.Mention -> {
                            items(
                                items = rankedMentionCandidates,
                                key = { candidate -> "mention:${candidate.key}" },
                                contentType = { "mention" },
                            ) { candidate ->
                                val displayTitle = if (candidate.kind == "file") {
                                    candidate.title
                                } else {
                                    candidate.tokenLabel
                                }
                                val displaySubtitle = if (candidate.kind == "file") {
                                    if (candidate.gitStatus.isNotEmpty()) {
                                        if (candidate.subtitle.isNotEmpty()) {
                                            "${candidate.subtitle} · ${candidate.gitStatus}"
                                        } else {
                                            candidate.gitStatus
                                        }
                                    } else {
                                        candidate.subtitle
                                    }
                                } else {
                                    candidate.subtitle
                                }
                                MentionAutocompleteRow(
                                    kind = candidate.kind,
                                    fileName = candidate.title,
                                    title = displayTitle,
                                    subtitle = displaySubtitle,
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        val token = candidate.tokenLabel.ifEmpty { "@${candidate.title}" }
                                        val replaced = draft.text.replaceRange(trigger.range, "$token ")
                                        onTextChange(replaced)
                                        when (candidate.kind) {
                                            "git_diff" -> onRegisterInlineMention(
                                                token,
                                                "git_diff",
                                                null,
                                                false,
                                                candidate.title.ifEmpty { "Working Tree Diff" },
                                            )
                                            "staged" -> onRegisterInlineMention(
                                                token,
                                                "git_diff",
                                                null,
                                                true,
                                                candidate.title.ifEmpty { "Staged Diff" },
                                            )
                                            "terminal" -> onRegisterInlineMention(
                                                token,
                                                "terminal",
                                                null,
                                                false,
                                                candidate.title.ifEmpty { terminalLabel },
                                            )
                                            else -> {
                                                val rawPath = candidate.filePath.ifEmpty { candidate.key }
                                                onRegisterInlineMention(
                                                    token,
                                                    "file",
                                                    rawPath,
                                                    false,
                                                    candidate.title,
                                                )
                                            }
                                        }
                                    },
                                )
                            }
                            if (rankedMentionCandidates.isEmpty()) {
                                item(key = "mention:empty", contentType = "empty") {
                                    Text(
                                        text = stringResource(R.string.composer_mentions_empty),
                                        style = typography.meta,
                                        color = colors.fgMuted,
                                        modifier = Modifier.padding(
                                            horizontal = OrbitSpacing.md,
                                            vertical = OrbitSpacing.sm,
                                        ),
                                    )
                                }
                            }
                        }

                        null -> Unit
                    }
                }
            }
        }

        // Composer Goal Shelf (H-28) — compact docked shelf above queued strip & Composer
        if (!isNewSession && !activeAgentId.isNullOrBlank() && resolvedStore != null) {
            ComposerGoalShelf(
                hostId = activeHostId,
                agentId = activeAgentId,
                goalRuns = goalRuns,
                tailTurnKey = tailTurnKey,
                turnCount = turnCount,
                onControlGoal = { goalId, action -> resolvedStore.controlGoalRun(goalId, action) },
                syncedDismissedGoalIds = dismissedGoalIds,
                onDismissGoal = { goalId -> resolvedStore.dismissGoalInShelf(goalId) },
            )
        }

        // Queued Prompts Strip (H-30: flat Desktop-parity actions + strict safety gate)
        if (queuedPrompts.isNotEmpty()) {
            QueuedPromptsDock(
                queuedPrompts = queuedPrompts,
                isAgentRunning = isAgentRunning,
                isAwaitingPermission = isAwaitingPermission,
                supportsSafeQueueFlush = supportsSafeQueueFlush,
                isPersonalAgent = isPersonalAgent,
                onSendOrSteer = { id ->
                    haptics.perform(OrbitHapticTier.SELECTION)
                    onSendQueuedPromptNow(id)
                },
                onEdit = { id ->
                    haptics.perform(OrbitHapticTier.SELECTION)
                    onEditQueuedPrompt(id)
                },
                onRemove = { id ->
                    haptics.perform(OrbitHapticTier.SELECTION)
                    onRemoveQueuedPrompt(id)
                },
            )
        }

        // Floating Desktop-Parity Composer Card (restrained elevation shadow + 1.dp hairline border)
        Surface(
            shape = containerShape,
            color = colors.elevated,
            tonalElevation = 0.dp,
            shadowElevation = if (colors.isDark) 3.dp else 4.dp,
            border = BorderStroke(1.dp, colors.borderDefault),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(
                modifier = Modifier.fillMaxWidth(),
            ) {
                // Non-slash Context & Staged Attachment Strip above input
                val showContextStrip = draft.stagedAttachments.isNotEmpty() ||
                    draft.isStagingAttachment ||
                    draft.mentionedFiles.isNotEmpty() ||
                    draft.includeGitDiff ||
                    draft.includeStagedDiff ||
                    draft.includeTerminal ||
                    draft.quotedSnippets.isNotEmpty()

                if (showContextStrip) {
                    LazyRow(
                        state = contextStripState,
                        modifier = Modifier
                            .fillMaxWidth()
                            .orbitHorizontalScrollDrawerArbitration(contextStripState)
                            .padding(
                                start = OrbitSpacing.md,
                                end = OrbitSpacing.md,
                                top = OrbitSpacing.xs,
                            ),
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        if (draft.isStagingAttachment) {
                            item(key = "staging_spinner", contentType = "spinner") {
                                Box(
                                    modifier = Modifier
                                        .size(32.dp)
                                        .clip(RoundedCornerShape(8.dp))
                                        .background(colors.subtleFill, RoundedCornerShape(8.dp)),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(14.dp),
                                        strokeWidth = 2.dp,
                                        color = colors.fgSecondary,
                                    )
                                }
                            }
                        }

                        items(
                            items = uniqueStagedAttachments,
                            key = { att -> "staged:${att.id}" },
                            contentType = { att ->
                                if (att.isImage && att.previewBytes != null) "image_thumb" else "chip"
                            },
                        ) { att ->
                            if (att.isImage && att.previewBytes != null) {
                                StagedImageThumbnailChip(
                                    item = att,
                                    onRemove = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        onRemoveStagedAttachment(att.id)
                                    },
                                )
                            } else {
                                RemovableComposerLucideChip(
                                    iconRes = orbitSemanticFileLucideIcon(att.filename),
                                    label = att.filename,
                                    onRemove = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        onRemoveStagedAttachment(att.id)
                                    },
                                )
                            }
                        }

                        items(
                            items = uniqueMentionedFiles,
                            key = { path -> "ref:$path" },
                            contentType = { "chip" },
                        ) { path ->
                            val short = OrbitFormatters.shortPath(path)
                            RemovableComposerLucideChip(
                                iconRes = orbitSemanticFileLucideIcon(short),
                                label = short,
                                onRemove = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    onRemoveFileMention(path)
                                },
                            )
                        }

                        if (draft.includeGitDiff) {
                            item(key = "ctx:diff", contentType = "chip") {
                                RemovableComposerLucideChip(
                                    iconRes = OrbitLucideIcons.FileDiff,
                                    label = "Working Diff",
                                    onRemove = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        onToggleGitDiff()
                                    },
                                )
                            }
                        }

                        if (draft.includeStagedDiff) {
                            item(key = "ctx:staged", contentType = "chip") {
                                RemovableComposerLucideChip(
                                    iconRes = OrbitLucideIcons.GitCompareArrows,
                                    label = "Staged Diff",
                                    onRemove = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        onToggleStagedDiff()
                                    },
                                )
                            }
                        }

                        if (draft.includeTerminal) {
                            item(key = "ctx:term", contentType = "chip") {
                                RemovableComposerLucideChip(
                                    iconRes = OrbitLucideIcons.SquareTerminal,
                                    label = terminalLabel,
                                    onRemove = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        onToggleTerminal()
                                    },
                                )
                            }
                        }

                        items(
                            items = uniqueQuotedSnippets,
                            key = { snippet -> "quote:${snippet.id}" },
                            contentType = { "chip" },
                        ) { snippet ->
                            RemovableComposerLucideChip(
                                iconRes = OrbitLucideIcons.Quote,
                                label = snippet.badgeLabel,
                                onRemove = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    onRemoveQuotedSnippet(snippet.id)
                                },
                            )
                        }
                    }
                }

                // Inline Input Row (`/` directive prefix lives INSIDE the input row; scales naturally with maxLines = 5)
                val placeholderText = stringResource(R.string.composer_placeholder)

                if (listening) {
                    Text(
                        text = stringResource(R.string.composer_voice_listening),
                        style = typography.meta.copy(fontFeatureSettings = "tnum"),
                        color = colors.fgSecondary,
                        modifier = Modifier
                            .padding(horizontal = OrbitSpacing.lg, vertical = 2.dp)
                            .semantics { liveRegion = LiveRegionMode.Polite },
                    )
                }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 36.dp)
                        .padding(
                            start = OrbitSpacing.lg,
                            end = OrbitSpacing.lg,
                            top = if (showContextStrip) 2.dp else 10.dp,
                            bottom = 2.dp,
                        ),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    if (!draft.activeSlashCommand.isNullOrBlank()) {
                        val slashChipShape = RoundedCornerShape(8.dp)
                        val slashInteraction = remember { MutableInteractionSource() }
                        val clearSlashDesc = "Clear ${draft.activeSlashCommand}"
                        Box(
                            modifier = Modifier
                                .minimumInteractiveComponentSize()
                                .heightIn(min = OrbitSpacing.touchTarget)
                                .widthIn(min = OrbitSpacing.touchTarget)
                                .clickable(
                                    interactionSource = slashInteraction,
                                    indication = null,
                                    role = Role.Button,
                                    onClickLabel = clearSlashDesc,
                                ) {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    onClearSlash()
                                }
                                .semantics(mergeDescendants = true) {
                                    contentDescription = clearSlashDesc
                                },
                            contentAlignment = Alignment.CenterStart,
                        ) {
                            Row(
                                modifier = Modifier
                                    .widthIn(max = 144.dp)
                                    .clip(slashChipShape)
                                    .background(colors.subtleFill, slashChipShape)
                                    .border(OrbitSpacing.hairline, colors.hairline, slashChipShape)
                                    .indication(slashInteraction, boundedRipple)
                                    .padding(horizontal = OrbitSpacing.sm, vertical = 4.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(4.dp),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = slashCommandLucideIcon(
                                        draft.activeSlashCommand.removePrefix("/").lowercase()
                                    ),
                                    contentDescription = null,
                                    tint = colors.fgSecondary,
                                    size = 12.dp,
                                )
                                Text(
                                    text = draft.activeSlashCommand,
                                    style = typography.codeMedium,
                                    color = colors.fgPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                    }

                    Box(
                        modifier = Modifier.weight(1f),
                        contentAlignment = Alignment.CenterStart,
                    ) {
                        if (draft.activeSlashCommand.isNullOrBlank() && draft.text.isEmpty()) {
                            Text(
                                text = placeholderText,
                                style = typography.body,
                                color = colors.fgMuted.copy(alpha = 0.65f),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        val dispatchKeyboardSend: () -> Unit = {
                            if (draft.canSend) {
                                if (isAgentBusy) {
                                    dispatchBusyWithBehavior(activeDeliveryBehavior)
                                } else {
                                    onSend()
                                }
                            }
                        }
                        BasicTextField(
                            value = draft.text,
                            onValueChange = onTextChange,
                            enabled = hasHost,
                            textStyle = typography.body.copy(color = colors.fgPrimary),
                            cursorBrush = SolidColor(colors.primary),
                            maxLines = 5,
                            keyboardOptions = KeyboardOptions(
                                capitalization = KeyboardCapitalization.Sentences,
                                imeAction = if (enterToSend) ImeAction.Send else ImeAction.Default,
                            ),
                            keyboardActions = KeyboardActions(
                                onSend = { dispatchKeyboardSend() }
                            ),
                            modifier = Modifier
                                .fillMaxWidth()
                                .onPreviewKeyEvent { event ->
                                    if (event.type == KeyEventType.KeyDown &&
                                        event.key == Key.Backspace &&
                                        draft.text.isEmpty() &&
                                        draft.activeSlashCommand != null
                                    ) {
                                        onClearSlash()
                                        true
                                    } else if (event.type == KeyEventType.KeyDown &&
                                        (event.key == Key.Enter || event.key == Key.NumPadEnter) &&
                                        (
                                            (event.isCtrlPressed || event.isMetaPressed) ||
                                                (enterToSend && !event.isShiftPressed && !event.isAltPressed)
                                            )
                                    ) {
                                        dispatchKeyboardSend()
                                        true
                                    } else {
                                        false
                                    }
                                },
                        )
                    }
                }

                // Bottom Control Bar (unified compact visual controls centered inside 48.dp touch hitboxes, H-31)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(start = 4.dp, end = 4.dp, bottom = 2.dp)
                        .heightIn(min = OrbitSpacing.touchTarget),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    // Left Cluster: `+` Attach, Model Pill, Fast Mode, Permissions Shield (Context occupancy lives in header `•••` menu)
                    Row(
                        modifier = Modifier
                            .weight(1f)
                            .orbitHorizontalScrollDrawerArbitration(toolbarScrollState)
                            .horizontalScroll(toolbarScrollState),
                        horizontalArrangement = Arrangement.spacedBy(2.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        // `+` Attachment Menu Button (`OrbitCompactDropdownMenu` + Lucide icons, H-33)
                        Box {
                            val addAttachmentDesc = stringResource(R.string.composer_add_attachment)
                            val plusInteraction = remember { MutableInteractionSource() }
                            Box(
                                modifier = Modifier
                                    .minimumInteractiveComponentSize()
                                    .size(OrbitSpacing.touchTarget)
                                    .clickable(
                                        interactionSource = plusInteraction,
                                        indication = null,
                                        enabled = hasHost,
                                        role = Role.Button,
                                        onClickLabel = addAttachmentDesc,
                                    ) {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        plusMenuExpanded = true
                                    }
                                    .semantics(mergeDescendants = true) {
                                        contentDescription = addAttachmentDesc
                                    },
                                contentAlignment = Alignment.Center,
                            ) {
                                Box(
                                    modifier = Modifier
                                        .size(32.dp)
                                        .clip(CircleShape)
                                        .background(colors.subtleFill, CircleShape)
                                        .border(OrbitSpacing.hairline, colors.hairline, CircleShape)
                                        .indication(plusInteraction, boundedRipple),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Plus,
                                        contentDescription = null,
                                        tint = if (hasHost) colors.fgPrimary else colors.fgMuted,
                                        size = 15.dp,
                                    )
                                }
                            }

                            OrbitCompactDropdownMenu(
                                expanded = plusMenuExpanded,
                                onDismissRequest = { plusMenuExpanded = false },
                                width = 224.dp,
                            ) {
                                OrbitMenuSectionHeader(
                                    title = stringResource(R.string.composer_attach_header),
                                )
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.composer_photos),
                                    lucideIconRes = OrbitLucideIcons.Image,
                                    onClick = {
                                        plusMenuExpanded = false
                                        photoPickerLauncher.launch(
                                            PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)
                                        )
                                    },
                                )
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.composer_camera),
                                    lucideIconRes = OrbitLucideIcons.Camera,
                                    onClick = {
                                        plusMenuExpanded = false
                                        runCatching {
                                            val camDir = File(context.cacheDir, "orbit_camera").apply { mkdirs() }
                                            val outFile = File(camDir, "orbit_cam_${System.currentTimeMillis()}.jpg")
                                            val uri = FileProvider.getUriForFile(
                                                context,
                                                "${context.packageName}.fileprovider",
                                                outFile,
                                            )
                                            pendingCameraFile = outFile
                                            cameraLauncher.launch(uri)
                                        }
                                    },
                                )
                                OrbitMenuActionRow(
                                    title = stringResource(R.string.composer_files),
                                    lucideIconRes = OrbitLucideIcons.Paperclip,
                                    onClick = {
                                        plusMenuExpanded = false
                                        filePickerLauncher.launch(arrayOf("*/*"))
                                    },
                                )
                            }
                        }

                        // Model Pill with OrbitProviderIcon (min 32.dp visual pill inside 48.dp touch target)
                        val pillShape = RoundedCornerShape(10.dp)
                        val modelInteraction = remember { MutableInteractionSource() }
                        val providerDisplay = OrbitFormatters.providerLabel(draft.provider)
                        val modelSelectorDesc = if (effortTag != null) {
                            "$providerDisplay, $modelLabel, $effortTag"
                        } else {
                            "$providerDisplay, $modelLabel"
                        }
                        Box(
                            modifier = Modifier
                                .minimumInteractiveComponentSize()
                                .heightIn(min = OrbitSpacing.touchTarget)
                                .clickable(
                                    interactionSource = modelInteraction,
                                    indication = null,
                                    role = Role.Button,
                                    onClickLabel = modelSelectorDesc,
                                ) {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    onOpenModelSelector()
                                }
                                .semantics(mergeDescendants = true) {
                                    contentDescription = modelSelectorDesc
                                },
                            contentAlignment = Alignment.Center,
                        ) {
                            Row(
                                modifier = Modifier
                                    .heightIn(min = 32.dp)
                                    .widthIn(min = 48.dp, max = 236.dp)
                                    .clip(pillShape)
                                    .background(colors.subtleFill, pillShape)
                                    .border(OrbitSpacing.hairline, colors.hairline, pillShape)
                                    .indication(modelInteraction, boundedRipple)
                                    .padding(horizontal = OrbitSpacing.sm, vertical = 5.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(5.dp),
                            ) {
                                OrbitProviderIcon(
                                    provider = draft.provider,
                                    size = 14.dp,
                                )
                                Text(
                                    text = modelLabel,
                                    style = typography.metaMedium,
                                    color = colors.fgPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f, fill = false),
                                )
                                if (effortTag != null) {
                                    Text(
                                        text = effortTag,
                                        style = typography.meta,
                                        color = colors.fgMuted,
                                        maxLines = 1,
                                        softWrap = false,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.ChevronDown,
                                    contentDescription = null,
                                    tint = colors.fgMuted,
                                    size = 12.dp,
                                )
                            }
                        }

                        // Fast Mode Toggle Pill — strictly gated on supportsFastMode (hidden for Gemini/Antigravity, H-27)
                        if (supportsFastMode) {
                            val fastPillShape = RoundedCornerShape(10.dp)
                            val fastInteraction = remember { MutableInteractionSource() }
                            val fastLabel = stringResource(R.string.composer_fast_mode_label)
                            val fastDesc = stringResource(
                                if (draft.fastMode) R.string.composer_fast_mode_on_a11y
                                else R.string.composer_fast_mode_off_a11y
                            )
                            Box(
                                modifier = Modifier
                                    .minimumInteractiveComponentSize()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .widthIn(min = OrbitSpacing.touchTarget)
                                    .toggleable(
                                        value = draft.fastMode,
                                        interactionSource = fastInteraction,
                                        indication = null,
                                        role = Role.Switch,
                                        onValueChange = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            onToggleFastMode()
                                        },
                                    )
                                    .semantics(mergeDescendants = true) {
                                        contentDescription = fastLabel
                                        stateDescription = fastDesc
                                    },
                                contentAlignment = Alignment.Center,
                            ) {
                                Row(
                                    modifier = Modifier
                                        .heightIn(min = 32.dp)
                                        .clip(fastPillShape)
                                        .background(
                                            if (draft.fastMode) colors.warning.copy(alpha = 0.16f) else Color.Transparent,
                                            fastPillShape,
                                        )
                                        .border(
                                            OrbitSpacing.hairline,
                                            if (draft.fastMode) colors.warning.copy(alpha = 0.45f) else Color.Transparent,
                                            fastPillShape,
                                        )
                                        .indication(fastInteraction, boundedRipple)
                                        .padding(
                                            horizontal = if (draft.fastMode) 8.dp else 7.dp,
                                            vertical = 5.dp,
                                        ),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(3.dp),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Zap,
                                        contentDescription = null,
                                        tint = if (draft.fastMode) colors.warning else colors.fgMuted,
                                        size = 14.dp,
                                    )
                                    if (draft.fastMode) {
                                        Text(
                                            text = stringResource(R.string.composer_fast),
                                            style = typography.metaSemiBold,
                                            color = colors.warning,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                }
                            }
                        }

                        // Compact Access Permissions Shield Button + Unified Menu (`32.dp` circle inside `48.dp` touch target)
                        if (!isPersonalAgent) {
                            Box {
                                val modeIconRes = permissionModeLucideIcon(normalizedMode)
                                val modeTint = when (normalizedMode) {
                                    FfiSessionMode.FullAccess -> colors.warning
                                    FfiSessionMode.Auto -> colors.relay
                                    else -> colors.fgSecondary
                                }
                                val permPrefix = stringResource(R.string.composer_access_permissions)
                                val permA11y = "$permPrefix: $localizedModeLabel"
                                val permInteraction = remember { MutableInteractionSource() }
                                Box(
                                    modifier = Modifier
                                        .minimumInteractiveComponentSize()
                                        .size(OrbitSpacing.touchTarget)
                                        .clickable(
                                            interactionSource = permInteraction,
                                            indication = null,
                                            role = Role.Button,
                                            onClickLabel = permA11y,
                                        ) {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            modeMenuExpanded = true
                                        }
                                        .semantics(mergeDescendants = true) {
                                            contentDescription = permA11y
                                        },
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Box(
                                        modifier = Modifier
                                            .size(32.dp)
                                            .clip(CircleShape)
                                            .indication(permInteraction, boundedRipple),
                                        contentAlignment = Alignment.Center,
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = modeIconRes,
                                            contentDescription = null,
                                            tint = modeTint,
                                            size = 15.dp,
                                        )
                                    }
                                }

                                OrbitCompactDropdownMenu(
                                    expanded = modeMenuExpanded,
                                    onDismissRequest = { modeMenuExpanded = false },
                                    width = 296.dp,
                                ) {
                                    OrbitMenuSectionHeader(
                                        title = stringResource(R.string.composer_perm_header),
                                    )
                                    OrbitMenuOptionRow(
                                        title = stringResource(R.string.composer_perm_always_ask),
                                        subtitle = stringResource(R.string.composer_perm_always_ask_hint),
                                        selected = normalizedMode == FfiSessionMode.Default,
                                        leading = {
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.Shield,
                                                contentDescription = null,
                                                tint = if (normalizedMode == FfiSessionMode.Default) {
                                                    colors.fgPrimary
                                                } else {
                                                    colors.fgSecondary
                                                },
                                                size = 15.dp,
                                            )
                                        },
                                        onClick = {
                                            modeMenuExpanded = false
                                            onSelectMode(FfiSessionMode.Default)
                                        },
                                    )
                                    OrbitMenuOptionRow(
                                        title = stringResource(R.string.composer_perm_auto),
                                        subtitle = stringResource(R.string.composer_perm_auto_hint),
                                        selected = normalizedMode == FfiSessionMode.Auto,
                                        leading = {
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.ShieldCheck,
                                                contentDescription = null,
                                                tint = colors.relay,
                                                size = 15.dp,
                                            )
                                        },
                                        onClick = {
                                            modeMenuExpanded = false
                                            onSelectMode(FfiSessionMode.Auto)
                                        },
                                    )
                                    OrbitMenuOptionRow(
                                        title = stringResource(R.string.composer_perm_accept_edits),
                                        subtitle = stringResource(R.string.composer_perm_accept_edits_hint),
                                        selected = normalizedMode == FfiSessionMode.AcceptEdits,
                                        leading = {
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.FilePenLine,
                                                contentDescription = null,
                                                tint = if (normalizedMode == FfiSessionMode.AcceptEdits) {
                                                    colors.fgPrimary
                                                } else {
                                                    colors.fgSecondary
                                                },
                                                size = 15.dp,
                                            )
                                        },
                                        onClick = {
                                            modeMenuExpanded = false
                                            onSelectMode(FfiSessionMode.AcceptEdits)
                                        },
                                    )
                                    OrbitMenuOptionRow(
                                        title = stringResource(R.string.composer_perm_full_access),
                                        subtitle = stringResource(R.string.composer_perm_full_access_hint),
                                        selected = normalizedMode == FfiSessionMode.FullAccess,
                                        leading = {
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.ShieldOff,
                                                contentDescription = null,
                                                tint = colors.warning,
                                                size = 15.dp,
                                            )
                                        },
                                        onClick = {
                                            modeMenuExpanded = false
                                            onSelectMode(FfiSessionMode.FullAccess)
                                        },
                                    )
                                }
                            }
                        }
                    }

                    // Single-Slot Stationary Circular Action (`32.dp` circle inside `48.dp` touch target + 300ms menu)
                    ComposerAction(
                        hasDraft = draft.canSend || draft.isStagingAttachment,
                        running = isAgentRunning,
                        enabled = hasHost,
                        onDictated = {
                            onTextChange(listOf(draft.text, it).filter(String::isNotBlank).joinToString(" "))
                        },
                        onListening = { listening = it },
                        onSubmit = {
                            if (isAgentBusy) {
                                dispatchBusyWithBehavior(activeDeliveryBehavior)
                            } else {
                                onSend()
                                val s = resolvedStore
                                val key = draftKey
                                if (s != null && key != null) {
                                    scope.launch { runSuspendCatching { s.deleteLocalComposerDraft(key) } }
                                }
                            }
                        },
                        onInterrupt = onInterrupt,
                        onNavigate = onVoiceNavigate,
                        isAwaitingPermission = isAwaitingPermission,
                        activeBehavior = activeDeliveryBehavior,
                        onSubmitWithBehavior = { chosen ->
                            if (!isAwaitingPermission) {
                                activeDeliveryBehavior = chosen
                            }
                            dispatchBusyWithBehavior(chosen)
                        },
                    )
                }
            }
        }
    }
}

@Composable
private fun QueuedPromptsDock(
    queuedPrompts: List<QueuedPromptItem>,
    isAgentRunning: Boolean,
    isAwaitingPermission: Boolean,
    supportsSafeQueueFlush: Boolean,
    isPersonalAgent: Boolean,
    onSendOrSteer: (String) -> Unit,
    onEdit: (String) -> Unit,
    onRemove: (String) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val queueShape = RoundedCornerShape(OrbitRadius.lg + 2.dp)
    val actionRipple = remember { ripple(bounded = true) }

    Surface(
        shape = queueShape,
        color = colors.elevated,
        tonalElevation = 0.dp,
        shadowElevation = if (colors.isDark) 1.dp else 2.dp,
        border = BorderStroke(1.dp, colors.borderDefault),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = OrbitSpacing.sm, vertical = OrbitSpacing.xs),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            if (queuedPrompts.size > 1) {
                Text(
                    text = stringResource(R.string.composer_queue_header, queuedPrompts.size),
                    style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                    color = colors.fgMuted,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier
                        .padding(horizontal = OrbitSpacing.xs, vertical = OrbitSpacing.xs)
                        .semantics { heading() },
                )
            }

            queuedPrompts.forEach { item ->
                key(item.id) {
                    val imageAttachments = remember(item.stagedAttachments) {
                        item.stagedAttachments.filter { it.isImage }
                    }
                    val visibleImages = remember(imageAttachments) {
                        imageAttachments.take(MAX_QUEUED_IMAGE_THUMBS)
                    }
                    val extraImageCount = (imageAttachments.size - MAX_QUEUED_IMAGE_THUMBS).coerceAtLeast(0)

                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = OrbitSpacing.touchTarget)
                            .clip(RoundedCornerShape(8.dp))
                            .padding(start = OrbitSpacing.xs, end = 0.dp, top = 2.dp, bottom = 2.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.CornerDownRight,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 13.dp,
                        )

                        if (visibleImages.isNotEmpty()) {
                            Row(
                                horizontalArrangement = Arrangement.spacedBy(3.dp),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                visibleImages.forEachIndexed { idx, img ->
                                    key(img.id) {
                                        val overflow = if (idx == visibleImages.lastIndex) extraImageCount else 0
                                        QueuedImageMiniThumb(item = img, overflowCount = overflow)
                                    }
                                }
                            }
                        }

                        if (!item.activeSlashCommand.isNullOrBlank()) {
                            Text(
                                text = item.activeSlashCommand,
                                style = typography.codeMedium,
                                color = colors.fgPrimary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier
                                    .widthIn(max = 108.dp)
                                    .clip(RoundedCornerShape(5.dp))
                                    .background(colors.subtleFill, RoundedCornerShape(5.dp))
                                    .padding(horizontal = 5.dp, vertical = 2.dp),
                            )
                        }

                        Text(
                            text = item.previewText,
                            style = typography.meta,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f),
                        )

                        // Flat Desktop-parity right-side actions with 48.dp M3 hitboxes & strict H-30 safety gate
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(0.dp),
                        ) {
                            if (!isPersonalAgent) {
                                when {
                                    isAwaitingPermission -> {
                                        Text(
                                            text = stringResource(R.string.composer_queue_waiting),
                                            style = typography.metaMedium,
                                            color = colors.fgMuted,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                            modifier = Modifier.padding(horizontal = 6.dp),
                                        )
                                    }
                                    !supportsSafeQueueFlush -> {
                                        Text(
                                            text = stringResource(R.string.stage_delivery_queued),
                                            style = typography.metaMedium,
                                            color = colors.fgMuted,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                            modifier = Modifier.padding(horizontal = 6.dp),
                                        )
                                    }
                                    else -> {
                                        val sendActionLabel = stringResource(
                                            if (isAgentRunning) R.string.composer_queue_steer
                                            else R.string.composer_queue_send
                                        )
                                        val sendInteraction = remember { MutableInteractionSource() }
                                        Box(
                                            modifier = Modifier
                                                .minimumInteractiveComponentSize()
                                                .heightIn(min = OrbitSpacing.touchTarget)
                                                .widthIn(min = OrbitSpacing.touchTarget)
                                                .clickable(
                                                    interactionSource = sendInteraction,
                                                    indication = null,
                                                    role = Role.Button,
                                                    onClickLabel = sendActionLabel,
                                                ) { onSendOrSteer(item.id) }
                                                .semantics(mergeDescendants = true) {},
                                            contentAlignment = Alignment.Center,
                                        ) {
                                            Row(
                                                modifier = Modifier
                                                    .heightIn(min = 30.dp)
                                                    .clip(RoundedCornerShape(6.dp))
                                                    .indication(sendInteraction, actionRipple)
                                                    .padding(horizontal = 6.dp, vertical = 4.dp),
                                                verticalAlignment = Alignment.CenterVertically,
                                                horizontalArrangement = Arrangement.spacedBy(3.dp),
                                            ) {
                                                OrbitLucideIcon(
                                                    iconRes = if (isAgentRunning) {
                                                        OrbitLucideIcons.ArrowRight
                                                    } else {
                                                        OrbitLucideIcons.Send
                                                    },
                                                    contentDescription = null,
                                                    tint = colors.fgSecondary,
                                                    size = 12.dp,
                                                )
                                                Text(
                                                    text = sendActionLabel,
                                                    style = typography.metaMedium,
                                                    color = colors.fgSecondary,
                                                    maxLines = 1,
                                                    softWrap = false,
                                                )
                                            }
                                        }
                                    }
                                }
                            }

                            val editDesc = stringResource(R.string.composer_queue_edit_a11y)
                            val editInteraction = remember { MutableInteractionSource() }
                            Box(
                                modifier = Modifier
                                    .minimumInteractiveComponentSize()
                                    .size(OrbitSpacing.touchTarget)
                                    .clickable(
                                        interactionSource = editInteraction,
                                        indication = null,
                                        role = Role.Button,
                                        onClickLabel = editDesc,
                                    ) { onEdit(item.id) }
                                    .semantics(mergeDescendants = true) {
                                        contentDescription = editDesc
                                    },
                                contentAlignment = Alignment.Center,
                            ) {
                                Box(
                                    modifier = Modifier
                                        .size(30.dp)
                                        .clip(RoundedCornerShape(6.dp))
                                        .indication(editInteraction, actionRipple),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Pencil,
                                        contentDescription = null,
                                        tint = colors.fgMuted,
                                        size = 13.dp,
                                    )
                                }
                            }

                            val removeDesc = stringResource(R.string.composer_queue_remove_a11y)
                            val removeInteraction = remember { MutableInteractionSource() }
                            Box(
                                modifier = Modifier
                                    .minimumInteractiveComponentSize()
                                    .size(OrbitSpacing.touchTarget)
                                    .clickable(
                                        interactionSource = removeInteraction,
                                        indication = null,
                                        role = Role.Button,
                                        onClickLabel = removeDesc,
                                    ) { onRemove(item.id) }
                                    .semantics(mergeDescendants = true) {
                                        contentDescription = removeDesc
                                    },
                                contentAlignment = Alignment.Center,
                            ) {
                                Box(
                                    modifier = Modifier
                                        .size(30.dp)
                                        .clip(RoundedCornerShape(6.dp))
                                        .indication(removeInteraction, actionRipple),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.X,
                                        contentDescription = null,
                                        tint = colors.fgMuted,
                                        size = 13.dp,
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun QueuedImageMiniThumb(
    item: StagedAttachmentItem,
    overflowCount: Int,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val bitmap = rememberDownsampledImageBitmap(
        itemId = item.id,
        previewBytes = item.previewBytes,
        targetPx = 96,
    )
    val shape = RoundedCornerShape(5.dp)
    val baseSizeModifier = if (overflowCount > 0) {
        Modifier
            .widthIn(min = 20.dp)
            .heightIn(min = 20.dp)
    } else {
        Modifier.size(20.dp)
    }
    Box(
        modifier = baseSizeModifier
            .clip(shape)
            .background(colors.surfaceRecessed, shape)
            .border(OrbitSpacing.hairline, colors.borderDefault, shape),
        contentAlignment = Alignment.Center,
    ) {
        if (bitmap != null) {
            Image(
                bitmap = bitmap,
                contentDescription = item.filename,
                contentScale = ContentScale.Crop,
                modifier = Modifier.matchParentSize(),
            )
        } else {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.Image,
                contentDescription = null,
                tint = colors.fgMuted,
                size = 11.dp,
            )
        }
        if (overflowCount > 0) {
            Box(
                modifier = Modifier
                    .matchParentSize()
                    .background(Color.Black.copy(alpha = 0.62f)),
            )
            Text(
                text = "+$overflowCount",
                style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                color = Color.White,
                maxLines = 1,
                softWrap = false,
                modifier = Modifier.padding(horizontal = 3.dp, vertical = 1.dp),
            )
        }
    }
}

@Composable
private fun MentionAutocompleteRow(
    kind: String,
    fileName: String,
    title: String,
    subtitle: String,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitChromeTokens.MenuMinRowHeight)
            .clickable(role = Role.Button, onClick = onClick)
            .semantics(mergeDescendants = true) {}
            .padding(
                horizontal = OrbitSpacing.md,
                vertical = OrbitChromeTokens.MenuRowVerticalPadding,
            ),
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        when (kind) {
            "staged" -> OrbitLucideIcon(
                iconRes = OrbitLucideIcons.GitCompareArrows,
                contentDescription = null,
                tint = colors.fgSecondary,
                size = 15.dp,
            )
            "git_diff" -> OrbitLucideIcon(
                iconRes = OrbitLucideIcons.FileDiff,
                contentDescription = null,
                tint = colors.fgSecondary,
                size = 15.dp,
            )
            "terminal" -> OrbitLucideIcon(
                iconRes = OrbitLucideIcons.SquareTerminal,
                contentDescription = null,
                tint = colors.fgSecondary,
                size = 15.dp,
            )
            else -> OrbitLucideIcon(
                iconRes = orbitSemanticFileLucideIcon(fileName),
                contentDescription = null,
                tint = colors.fgSecondary,
                size = OrbitSpacing.iconSm,
            )
        }
        Text(
            text = title,
            style = typography.codeMedium,
            color = colors.fgPrimary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = if (subtitle.isNotEmpty()) {
                Modifier.widthIn(max = 200.dp)
            } else {
                Modifier.weight(1f)
            },
        )
        if (subtitle.isNotEmpty()) {
            Text(
                text = subtitle,
                style = typography.meta,
                color = colors.fgMuted,
                maxLines = 1,
                overflow = if (kind == "file") TextOverflow.MiddleEllipsis else TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
        }
    }
}

@Composable
private fun StagedImageThumbnailChip(
    item: StagedAttachmentItem,
    onRemove: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val bitmap = rememberDownsampledImageBitmap(
        itemId = item.id,
        previewBytes = item.previewBytes,
        targetPx = 192,
    )
    val thumbShape = RoundedCornerShape(10.dp)
    val removeDesc = "Remove ${item.filename}"
    Box(
        modifier = Modifier
            .minimumInteractiveComponentSize()
            .size(OrbitSpacing.touchTarget)
            .clip(thumbShape)
            .clickable(
                role = Role.Button,
                onClickLabel = removeDesc,
                onClick = onRemove,
            )
            .semantics(mergeDescendants = true) {
                contentDescription = removeDesc
            },
    ) {
        if (bitmap != null) {
            Image(
                bitmap = bitmap,
                contentDescription = null,
                contentScale = ContentScale.Crop,
                modifier = Modifier
                    .fillMaxSize()
                    .border(OrbitSpacing.hairline, colors.hairline, thumbShape),
            )
        } else {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(colors.subtleFill, thumbShape)
                    .border(OrbitSpacing.hairline, colors.hairline, thumbShape),
                contentAlignment = Alignment.Center,
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Image,
                    contentDescription = null,
                    tint = colors.fgSecondary,
                    size = 18.dp,
                )
            }
        }
        Box(
            modifier = Modifier
                .align(Alignment.TopEnd)
                .padding(2.dp)
                .size(18.dp)
                .clip(CircleShape)
                .background(Color.Black.copy(alpha = 0.72f), CircleShape),
            contentAlignment = Alignment.Center,
        ) {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.X,
                contentDescription = null,
                tint = Color.White,
                size = 10.dp,
            )
        }
    }
}

@Composable
private fun RemovableComposerLucideChip(
    @DrawableRes iconRes: Int,
    label: String,
    onRemove: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val shape = RoundedCornerShape(8.dp)
    val removeDesc = "Remove $label"
    val interactionSource = remember { MutableInteractionSource() }
    val chipRipple = remember { ripple(bounded = true) }
    Box(
        modifier = Modifier
            .minimumInteractiveComponentSize()
            .heightIn(min = OrbitSpacing.touchTarget)
            .widthIn(min = OrbitSpacing.touchTarget)
            .clickable(
                interactionSource = interactionSource,
                indication = null,
                role = Role.Button,
                onClickLabel = removeDesc,
                onClick = onRemove,
            )
            .semantics(mergeDescendants = true) {
                contentDescription = removeDesc
            },
        contentAlignment = Alignment.Center,
    ) {
        Row(
            modifier = Modifier
                .heightIn(min = 30.dp)
                .clip(shape)
                .background(colors.subtleFill, shape)
                .border(OrbitSpacing.hairline, colors.hairline, shape)
                .indication(interactionSource, chipRipple)
                .padding(start = OrbitSpacing.sm, end = 6.dp, top = 5.dp, bottom = 5.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            OrbitLucideIcon(
                iconRes = iconRes,
                contentDescription = null,
                tint = colors.fgSecondary,
                size = 13.dp,
            )
            Text(
                text = label,
                style = typography.metaMedium,
                color = colors.fgPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.widthIn(max = 148.dp),
            )
            Spacer(modifier = Modifier.size(1.dp))
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.X,
                contentDescription = null,
                tint = colors.fgMuted,
                size = 12.dp,
            )
        }
    }
}
