package dev.orbit.android.ui.sheets

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import android.os.PersistableBundle
import android.os.SystemClock
import androidx.activity.compose.BackHandler
import androidx.annotation.DrawableRes
import androidx.annotation.StringRes
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.EnterTransition
import androidx.compose.animation.ExitTransition
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.ButtonColors
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchColors
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.Placeable
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.LocalViewModelStoreOwner
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.ui.shell.formatCompactHostCardLabel
import dev.orbit.android.ui.theme.OrbitAppearanceMode
import dev.orbit.android.ui.theme.OrbitColors
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitGroupedSectionHeader
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import dev.orbit.android.ui.theme.rememberReducedMotionEnabled
import java.time.Duration
import java.time.Instant
import java.time.OffsetDateTime
import java.util.Locale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import uniffi.orbit_ffi_uniffi.FfiCloudSyncState
import uniffi.orbit_ffi_uniffi.FfiCloudSyncStatus
import uniffi.orbit_ffi_uniffi.FfiConnectionState
import uniffi.orbit_ffi_uniffi.FfiHostCard
import uniffi.orbit_ffi_uniffi.FfiHostRouteMode
import uniffi.orbit_ffi_uniffi.FfiProviderQuota
import uniffi.orbit_ffi_uniffi.FfiPushRegistrationStatus
import uniffi.orbit_ffi_uniffi.FfiSessionMode
import uniffi.orbit_ffi_uniffi.FfiStepDisplayMode

// ---------------------------------------------------------------------------
// Settings Navigation Model & Trilingual Search Catalog (H-51, H-52, H-54)
// ---------------------------------------------------------------------------

internal enum class SettingsGroupId {
    PREFERENCES,
    FLEET_SYNC,
    AGENTS_SAFETY,
    CONTEXT_EXTENSIONS,
}

enum class SettingsDestination {
    ROOT,
    GENERAL,
    APPEARANCE,
    NOTIFICATIONS,
    HOSTS,
    HOST_DETAIL,
    PAIR_HOST,
    CLOUD_SYNC,
    ARCHIVED_SESSIONS,
    AGENTS_MODELS,
    PERMISSIONS_GUARDIAN,
    USAGE_QUOTAS,
    MCP,
    SKILLS,
    MEMORY,
    PLUGINS,
    SANDBOX,
}

internal data class SettingsRoute(
    val destination: SettingsDestination,
    val hostId: String = "",
    val focusKey: String = "",
    val routeId: Long = 0L,
)

internal data class SettingsSearchEntry(
    val id: String,
    val group: SettingsGroupId,
    val destination: SettingsDestination,
    val focusKey: String,
    val requiresHost: Boolean,
    val titleEn: String,
    val titleZh: String,
    val titleJa: String,
    val groupEn: String,
    val groupZh: String,
    val groupJa: String,
    val keywords: String,
)

internal data class SettingsSearchHit(
    val entry: SettingsSearchEntry,
    val score: Int,
)

internal val ORBIT_SETTINGS_SEARCH_CATALOG: List<SettingsSearchEntry> = listOf(
    // Group 1: Preferences
    SettingsSearchEntry(
        id = "pref_general",
        group = SettingsGroupId.PREFERENCES,
        destination = SettingsDestination.GENERAL,
        focusKey = "general",
        requiresHost = false,
        titleEn = "General",
        titleZh = "通用",
        titleJa = "一般",
        groupEn = "Preferences",
        groupZh = "偏好设置",
        groupJa = "環境設定",
        keywords = "general preferences language locale send behavior about version 通用 偏好 语言 默认发送 版本 一般 言語 送信 バージョン",
    ),
    SettingsSearchEntry(
        id = "pref_default_permission_mode",
        group = SettingsGroupId.PREFERENCES,
        destination = SettingsDestination.GENERAL,
        focusKey = "default_mode",
        requiresHost = false,
        titleEn = "Default Permission Mode",
        titleZh = "默认权限模式",
        titleJa = "デフォルト権限モード",
        groupEn = "Preferences",
        groupZh = "偏好设置",
        groupJa = "環境設定",
        keywords = "permission mode default always ask auto guardian accept edits full access 默认权限模式 审批 模式 権限モード 自動承認",
    ),
    SettingsSearchEntry(
        id = "pref_send_behavior",
        group = SettingsGroupId.PREFERENCES,
        destination = SettingsDestination.GENERAL,
        focusKey = "send_behavior",
        requiresHost = false,
        titleEn = "Default Send Behavior While Running",
        titleZh = "代理运行时的默认发送行为",
        titleJa = "実行中のデフォルト送信動作",
        groupEn = "Preferences",
        groupZh = "偏好设置",
        groupJa = "環境設定",
        keywords = "send behavior queue steer interrupt composer running 排队 引导 中断 发送行为 キュー ステア 中断 送信",
    ),
    SettingsSearchEntry(
        id = "pref_language",
        group = SettingsGroupId.PREFERENCES,
        destination = SettingsDestination.GENERAL,
        focusKey = "language",
        requiresHost = false,
        titleEn = "App Language",
        titleZh = "应用语言",
        titleJa = "アプリの言語",
        groupEn = "Preferences",
        groupZh = "偏好设置",
        groupJa = "環境設定",
        keywords = "language locale i18n english chinese japanese zh_cn ja_jp 语言 简体中文 日语 言語 日本語",
    ),
    SettingsSearchEntry(
        id = "pref_appearance",
        group = SettingsGroupId.PREFERENCES,
        destination = SettingsDestination.APPEARANCE,
        focusKey = "appearance",
        requiresHost = false,
        titleEn = "Appearance",
        titleZh = "外观",
        titleJa = "外観",
        groupEn = "Preferences",
        groupZh = "偏好设置",
        groupJa = "環境設定",
        keywords = "appearance theme mode system light dark color scheme 外观 主题 深色 浅色 跟随系统 外観 テーマ ダーク ライト システム",
    ),
    SettingsSearchEntry(
        id = "pref_step_display",
        group = SettingsGroupId.PREFERENCES,
        destination = SettingsDestination.APPEARANCE,
        focusKey = "step_display",
        requiresHost = false,
        titleEn = "Step display",
        titleZh = "步骤展示方式",
        titleJa = "ステップの表示",
        groupEn = "Preferences",
        groupZh = "偏好设置",
        groupJa = "環境設定",
        keywords = "step display steps thinking tool group expand collapse active only always collapsed expanded coalesce exploration 步骤 展示方式 展开 折叠 思考 工具 仅展开当前 始终折叠 始终展开 ステップ 表示 思考 ツール 展開 折りたたむ 実行中のみ 常に展開 常に折りたたむ",
    ),
    SettingsSearchEntry(
        id = "pref_notifications",
        group = SettingsGroupId.PREFERENCES,
        destination = SettingsDestination.NOTIFICATIONS,
        focusKey = "notifications",
        requiresHost = false,
        titleEn = "Notifications",
        titleZh = "通知",
        titleJa = "通知",
        groupEn = "Preferences",
        groupZh = "偏好设置",
        groupJa = "環境設定",
        keywords = "notifications alert permission turn error goal timer preview 通知 推送 提醒 权限 通知 アラート 承認",
    ),
    // Group 2: Fleet & Sync
    SettingsSearchEntry(
        id = "fleet_hosts",
        group = SettingsGroupId.FLEET_SYNC,
        destination = SettingsDestination.HOSTS,
        focusKey = "hosts",
        requiresHost = false,
        titleEn = "Hosts",
        titleZh = "主机管理",
        titleJa = "ホスト",
        groupEn = "Fleet & Sync",
        groupZh = "主机与同步",
        groupJa = "フリートと同期",
        keywords = "hosts fleet relay direct route mode daemon 主机 配对 中继 直连 路由 ホスト フリート リレー",
    ),
    SettingsSearchEntry(
        id = "fleet_host_detail",
        group = SettingsGroupId.FLEET_SYNC,
        destination = SettingsDestination.HOST_DETAIL,
        focusKey = "host_detail",
        requiresHost = true,
        titleEn = "Host Details & Pairing QR",
        titleZh = "主机详情与配对二维码",
        titleJa = "ホスト詳細とペアリングQR",
        groupEn = "Fleet & Sync",
        groupZh = "主机与同步",
        groupJa = "フリートと同期",
        keywords = "host detail share pairing qr uri export mesh pubkey reconnect direct relay 主机详情 分享配对 二维码 导出 网格 公钥 重连 ホスト詳細 ペアリングQR 共有 エクスポート メッシュ",
    ),
    SettingsSearchEntry(
        id = "fleet_pair_host",
        group = SettingsGroupId.FLEET_SYNC,
        destination = SettingsDestination.PAIR_HOST,
        focusKey = "pair_host",
        requiresHost = false,
        titleEn = "Pair New Host",
        titleZh = "配对新主机",
        titleJa = "新しいホストをペアリング",
        groupEn = "Fleet & Sync",
        groupZh = "主机与同步",
        groupJa = "フリートと同期",
        keywords = "pair new host scan qr code paste uri orbit://pair 配对新主机 添加主机 扫码配对 粘贴 新しいホストをペアリング ホスト追加 スキャン",
    ),
    SettingsSearchEntry(
        id = "fleet_cloud_sync",
        group = SettingsGroupId.FLEET_SYNC,
        destination = SettingsDestination.CLOUD_SYNC,
        focusKey = "cloud_sync",
        requiresHost = false,
        titleEn = "Cloud Sync",
        titleZh = "云同步",
        titleJa = "クラウド同期",
        groupEn = "Fleet & Sync",
        groupZh = "主机与同步",
        groupJa = "フリートと同期",
        keywords = "cloud sync github gist e2ee vault device link qr passphrase auto sync token 云同步 密钥 口令 设备关联 クラウド同期 パスフレーズ",
    ),
    SettingsSearchEntry(
        id = "fleet_archived_sessions",
        group = SettingsGroupId.FLEET_SYNC,
        destination = SettingsDestination.ARCHIVED_SESSIONS,
        focusKey = "archived_sessions",
        requiresHost = false,
        titleEn = "Archived Sessions",
        titleZh = "归档会话",
        titleJa = "アーカイブ済みセッション",
        groupEn = "Fleet & Sync",
        groupZh = "主机与同步",
        groupJa = "フリートと同期",
        keywords = "archived sessions conversations threads restore recover delete permanently empty archive 归档 已归档 会话 对话 恢复 永久删除 清空 アーカイブ 復元 完全削除",
    ),
    // Group 3: Agents & Safety
    SettingsSearchEntry(
        id = "agents_models",
        group = SettingsGroupId.AGENTS_SAFETY,
        destination = SettingsDestination.AGENTS_MODELS,
        focusKey = "agents_models",
        requiresHost = true,
        titleEn = "Agents & Models",
        titleZh = "代理与模型",
        titleJa = "エージェントとモデル",
        groupEn = "Agents & Safety",
        groupZh = "代理与安全",
        groupJa = "エージェントと安全",
        keywords = "agents models providers default effort claude codex antigravity pi acp registry custom test 代理 模型 提供商 推理深度 注册表 エージェント モデル プロバイダー レジストリ",
    ),
    SettingsSearchEntry(
        id = "agents_permissions_guardian",
        group = SettingsGroupId.AGENTS_SAFETY,
        destination = SettingsDestination.PERMISSIONS_GUARDIAN,
        focusKey = "permissions_guardian",
        requiresHost = true,
        titleEn = "Permissions & Guardian",
        titleZh = "权限与 Guardian",
        titleJa = "権限と Guardian",
        groupEn = "Agents & Safety",
        groupZh = "代理与安全",
        groupJa = "エージェントと安全",
        keywords = "permissions guardian policy auto approve risk threshold rules allow deny safety 权限规则 权限 审批 自动批准 风险阈值 安全策略 権限ルール 権限 ガーディアン 承認 ルール",
    ),
    SettingsSearchEntry(
        id = "agents_usage_quotas",
        group = SettingsGroupId.AGENTS_SAFETY,
        destination = SettingsDestination.USAGE_QUOTAS,
        focusKey = "usage_quotas",
        requiresHost = true,
        titleEn = "Usage & Quotas",
        titleZh = "用量与配额",
        titleJa = "使用量とクォータ",
        groupEn = "Agents & Safety",
        groupZh = "代理与安全",
        groupJa = "エージェントと安全",
        keywords = "usage insights quotas tokens cost 7d 30d forecast burn rate rate limit 用量 费用 配额 预测 令牌 使用量 トークン コスト 割当 クォータ",
    ),
    // Group 4: Context & Extensions
    SettingsSearchEntry(
        id = "ext_mcp",
        group = SettingsGroupId.CONTEXT_EXTENSIONS,
        destination = SettingsDestination.MCP,
        focusKey = "mcp",
        requiresHost = true,
        titleEn = "MCP Servers",
        titleZh = "MCP 服务器",
        titleJa = "MCP サーバー",
        groupEn = "Context & Extensions",
        groupZh = "上下文与扩展",
        groupJa = "コンテキストと拡張",
        keywords = "mcp model context protocol external servers stdio http toggle tools 工具 服务 启停 MCPサーバー サーバー",
    ),
    SettingsSearchEntry(
        id = "ext_skills",
        group = SettingsGroupId.CONTEXT_EXTENSIONS,
        destination = SettingsDestination.SKILLS,
        focusKey = "skills",
        requiresHost = true,
        titleEn = "Skills",
        titleZh = "技能",
        titleJa = "スキル",
        groupEn = "Context & Extensions",
        groupZh = "上下文与扩展",
        groupJa = "コンテキストと拡張",
        keywords = "skills skill.md workflows commands triggers read only 技能 扩展 命令 スキル コマンド",
    ),
    SettingsSearchEntry(
        id = "ext_memory",
        group = SettingsGroupId.CONTEXT_EXTENSIONS,
        destination = SettingsDestination.MEMORY,
        focusKey = "memory",
        requiresHost = true,
        titleEn = "Project Memory",
        titleZh = "项目记忆",
        titleJa = "プロジェクトメモリ",
        groupEn = "Context & Extensions",
        groupZh = "上下文与扩展",
        groupJa = "コンテキストと拡張",
        keywords = "project memory conventions architecture confirm delete hypothesis 项目记忆 确认 删除 プロジェクトメモリ 確認 削除",
    ),
    SettingsSearchEntry(
        id = "ext_plugins",
        group = SettingsGroupId.CONTEXT_EXTENSIONS,
        destination = SettingsDestination.PLUGINS,
        focusKey = "plugins",
        requiresHost = true,
        titleEn = "Plugins",
        titleZh = "插件",
        titleJa = "プラグイン",
        groupEn = "Context & Extensions",
        groupZh = "上下文与扩展",
        groupJa = "コンテキストと拡張",
        keywords = "plugins wasm extensions enable disable capabilities 插件 扩展 启停 プラグイン 有効 無効",
    ),
    SettingsSearchEntry(
        id = "ext_sandbox",
        group = SettingsGroupId.CONTEXT_EXTENSIONS,
        destination = SettingsDestination.SANDBOX,
        focusKey = "sandbox",
        requiresHost = true,
        titleEn = "OS Sandbox",
        titleZh = "系统沙箱",
        titleJa = "OS サンドボックス",
        groupEn = "Context & Extensions",
        groupZh = "上下文与扩展",
        groupJa = "コンテキストと拡張",
        keywords = "sandbox os policy isolation workspace write strict read only network credential paths 沙箱 隔离 只读 网络 サンドボックス 隔離 ネットワーク",
    ),
)

private val SettingsWhitespaceRegex = Regex("\\s+")

private data class IndexedSettingsSearchEntry(
    val entry: SettingsSearchEntry,
    val titleEnLower: String,
    val titleZhLower: String,
    val titleJaLower: String,
    val titlesLower: String,
    val groupsLower: String,
    val haystackLower: String,
)

private val INDEXED_SETTINGS_SEARCH_CATALOG: List<IndexedSettingsSearchEntry> by lazy {
    ORBIT_SETTINGS_SEARCH_CATALOG.map { entry ->
        val tEn = entry.titleEn.lowercase(Locale.ROOT)
        val tZh = entry.titleZh.lowercase(Locale.ROOT)
        val tJa = entry.titleJa.lowercase(Locale.ROOT)
        val titles = "$tEn $tZh $tJa"
        val groups = "${entry.groupEn} ${entry.groupZh} ${entry.groupJa}".lowercase(Locale.ROOT)
        val haystack = "$titles $groups ${entry.keywords.lowercase(Locale.ROOT)} ${entry.destination.name.lowercase(Locale.ROOT)}"
        IndexedSettingsSearchEntry(
            entry = entry,
            titleEnLower = tEn,
            titleZhLower = tZh,
            titleJaLower = tJa,
            titlesLower = titles,
            groupsLower = groups,
            haystackLower = haystack,
        )
    }
}

internal fun searchOrbitSettings(query: String): List<SettingsSearchHit> {
    val clean = query.trim().lowercase(Locale.ROOT)
    if (clean.isEmpty()) return emptyList()
    val tokens = clean.split(SettingsWhitespaceRegex).filter { it.isNotEmpty() }
    if (tokens.isEmpty()) return emptyList()

    val hits = mutableListOf<SettingsSearchHit>()
    for (indexed in INDEXED_SETTINGS_SEARCH_CATALOG) {
        var matchedAll = true
        var score = 0
        for (tok in tokens) {
            if (!indexed.haystackLower.contains(tok)) {
                matchedAll = false
                break
            }
            score += when {
                indexed.titlesLower.contains(tok) -> 30
                indexed.groupsLower.contains(tok) -> 15
                else -> 8
            }
        }
        if (matchedAll) {
            val tEn = indexed.titleEnLower
            val tZh = indexed.titleZhLower
            val tJa = indexed.titleJaLower
            if (tEn == clean || tZh == clean || tJa == clean) {
                score += 50
            } else if (tEn.startsWith(clean) || tZh.startsWith(clean) || tJa.startsWith(clean)) {
                score += 20
            }
            hits.add(SettingsSearchHit(entry = indexed.entry, score = score))
        }
    }
    return hits.sortedByDescending { it.score }
}

private fun localizeSearchTitle(entry: SettingsSearchEntry, locale: Locale): String =
    when (locale.language.lowercase(Locale.ROOT)) {
        "zh" -> entry.titleZh
        "ja" -> entry.titleJa
        else -> entry.titleEn
    }

private fun localizeSearchGroup(entry: SettingsSearchEntry, locale: Locale): String =
    when (locale.language.lowercase(Locale.ROOT)) {
        "zh" -> entry.groupZh
        "ja" -> entry.groupJa
        else -> entry.groupEn
    }

// ---------------------------------------------------------------------------
// Store Lookup Helper (matches OmniComposer.kt pattern)
// ---------------------------------------------------------------------------

@Composable
internal fun rememberOrbitSettingsStore(): OrbitAndroidStore? {
    val owner = LocalViewModelStoreOwner.current
    return remember(owner) {
        owner?.let {
            runCatching { ViewModelProvider(it)[OrbitAndroidStore::class.java] }.getOrNull()
        }
    }
}

private fun snapshotSettingsUiState(store: OrbitAndroidStore): OrbitUiState = store.state.value

private fun settingsUiStateFlow(store: OrbitAndroidStore): Flow<OrbitUiState> =
    store.state.distinctUntilChanged { old, new ->
        old.hosts == new.hosts &&
            old.selectedHostId == new.selectedHostId &&
            old.activeCwd == new.activeCwd &&
            old.projects == new.projects &&
            old.hostDetail == new.hostDetail &&
            old.composer.mode == new.composer.mode &&
            old.composer.provider == new.composer.provider &&
            old.composer.model == new.composer.model &&
            old.composer.effort == new.composer.effort &&
            old.pushDevicesSnapshot == new.pushDevicesSnapshot &&
            old.cloudSyncStatus == new.cloudSyncStatus &&
            old.cloudSyncDeviceFlow == new.cloudSyncDeviceFlow &&
            old.cloudSyncBusy == new.cloudSyncBusy &&
            old.cloudSyncError == new.cloudSyncError &&
            old.guardianSnapshot == new.guardianSnapshot &&
            old.permissionRules == new.permissionRules &&
            old.localDaemonUri == new.localDaemonUri &&
            old.stepDisplayMode == new.stepDisplayMode &&
            old.lastError == new.lastError
    }

// ---------------------------------------------------------------------------
// Bounded Non-Looping Pull-to-Refresh Guard (H-50, H-57)
// ---------------------------------------------------------------------------

internal class OrbitPullRefreshGuard(
    private val minSettleMs: Long = 160L,
    private val maxWaitMs: Long = 10_000L,
) {
    private var epoch: Long = 0L
    private var activeScopeKey: String = ""
    private var refreshing: Boolean = false
    private var disposed: Boolean = false

    fun onScopeChanged(nextScopeKey: String, onRefreshingChanged: (Boolean) -> Unit) {
        val clean = nextScopeKey.trim()
        if (clean == activeScopeKey && !refreshing) return
        activeScopeKey = clean
        epoch += 1L
        if (refreshing) {
            refreshing = false
            onRefreshingChanged(false)
        }
    }

    fun dispose(onRefreshingChanged: (Boolean) -> Unit) {
        disposed = true
        epoch += 1L
        if (refreshing) {
            refreshing = false
            onRefreshingChanged(false)
        }
    }

    fun trigger(
        coroutineScope: CoroutineScope,
        scopeKey: String,
        onRefreshingChanged: (Boolean) -> Unit,
        work: suspend () -> Unit,
    ) {
        if (disposed) return
        val clean = scopeKey.trim()
        if (refreshing && activeScopeKey == clean) return
        epoch += 1L
        val myEpoch = epoch
        activeScopeKey = clean
        refreshing = true
        onRefreshingChanged(true)

        coroutineScope.launch {
            val startedMs = SystemClock.elapsedRealtime()
            try {
                withTimeoutOrNull(maxWaitMs) {
                    work()
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (_: Throwable) {
                // Bounded settle always clears indicator even when an RPC fails.
            } finally {
                val elapsed = SystemClock.elapsedRealtime() - startedMs
                val remaining = minSettleMs - elapsed
                if (remaining > 0L && !disposed && epoch == myEpoch) {
                    delay(remaining)
                }
                if (!disposed && epoch == myEpoch) {
                    refreshing = false
                    onRefreshingChanged(false)
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun OrbitSettingsPullRefreshContainer(
    scopeKey: String,
    onRefresh: suspend () -> Unit,
    modifier: Modifier = Modifier,
    minSettleMs: Long = 160L,
    maxWaitMs: Long = 10_000L,
    content: @Composable BoxScope.() -> Unit,
) {
    val colors = OrbitTheme.colors
    val haptics = rememberOrbitHaptics()
    val coroutineScope = rememberCoroutineScope()
    val pullState = rememberPullToRefreshState()
    val guard = remember(minSettleMs, maxWaitMs) {
        OrbitPullRefreshGuard(minSettleMs = minSettleMs, maxWaitMs = maxWaitMs)
    }
    var isRefreshing by remember { mutableStateOf(false) }

    LaunchedEffect(scopeKey) {
        guard.onScopeChanged(scopeKey) { isRefreshing = it }
    }
    DisposableEffect(guard) {
        onDispose { guard.dispose { isRefreshing = it } }
    }

    PullToRefreshBox(
        isRefreshing = isRefreshing,
        onRefresh = {
            haptics.perform(OrbitHapticTier.SELECTION)
            guard.trigger(
                coroutineScope = coroutineScope,
                scopeKey = scopeKey,
                onRefreshingChanged = { isRefreshing = it },
                work = onRefresh,
            )
        },
        state = pullState,
        modifier = modifier.fillMaxSize(),
        indicator = {
            PullToRefreshDefaults.Indicator(
                state = pullState,
                isRefreshing = isRefreshing,
                containerColor = colors.elevated,
                color = colors.primary,
                modifier = Modifier.align(Alignment.TopCenter),
            )
        },
        content = content,
    )
}

// ---------------------------------------------------------------------------
// Standalone Full-Screen 4-Group Settings Entry Point (H-51, H-52, H-54, H-58)
// ---------------------------------------------------------------------------

@Suppress("UNUSED_PARAMETER")
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsSheet(
    onRouter: () -> Unit,
    appearanceMode: OrbitAppearanceMode,
    stepDisplayMode: FfiStepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
    hosts: List<FfiHostCard>,
    selectedHostId: String?,
    quotas: List<FfiProviderQuota>,
    cloudSyncStatus: FfiCloudSyncStatus? = null,
    pushRegistrationStatus: FfiPushRegistrationStatus? = null,
    onSelectAppearance: (OrbitAppearanceMode) -> Unit,
    onSelectStepDisplayMode: ((FfiStepDisplayMode) -> Unit)? = null,
    onSelectHost: (String) -> Unit,
    onOpenPairHost: () -> Unit,
    onOpenCloudSync: () -> Unit = {},
    onReconnectHost: (String) -> Unit,
    onSaveHostConfig: (
        hostId: String,
        customName: String?,
        routeMode: FfiHostRouteMode,
        customDirectEndpoint: String?,
        relayUrl: String?,
    ) -> Unit,
    onRemoveHost: (String) -> Unit,
    onRefreshQuotas: () -> Unit,
    onShowToast: (String) -> Unit,
    onDismiss: () -> Unit,
    initialDestination: SettingsDestination? = null,
) {
    val colors = OrbitTheme.colors
    val haptics = rememberOrbitHaptics()
    val reducedMotion = rememberReducedMotionEnabled()
    val focusManager = LocalFocusManager.current
    val store = rememberOrbitSettingsStore()
    val liveUi: OrbitUiState? = if (store != null) {
        val initialUi = remember(store) { snapshotSettingsUiState(store) }
        remember(store) { settingsUiStateFlow(store) }
            .collectAsStateWithLifecycle(initialValue = initialUi)
            .value
    } else {
        null
    }

    val effectiveHosts = liveUi?.hosts ?: hosts
    val effectiveSelectedHostId = liveUi?.selectedHostId ?: selectedHostId
    val effectiveCloudSyncStatus = liveUi?.cloudSyncStatus ?: cloudSyncStatus
    val effectiveQuotas = liveUi?.hostDetail?.quotas ?: quotas
    val effectiveStepDisplayMode = liveUi?.stepDisplayMode ?: stepDisplayMode

    var targetHostId by remember {
        mutableStateOf(effectiveSelectedHostId ?: effectiveHosts.firstOrNull()?.hostId.orEmpty())
    }
    var rootScopeEpoch by remember { mutableIntStateOf(0) }
    var searchQuery by remember { mutableStateOf("") }
    var navStack by remember(initialDestination) {
        mutableStateOf(
            if (initialDestination != null && initialDestination != SettingsDestination.ROOT) {
                listOf(
                    SettingsRoute(
                        destination = initialDestination,
                        hostId = effectiveSelectedHostId ?: effectiveHosts.firstOrNull()?.hostId.orEmpty(),
                        focusKey = initialDestination.name.lowercase(),
                        routeId = 1L,
                    ),
                )
            } else {
                emptyList()
            },
        )
    }
    var nextRouteSeq by remember(initialDestination) {
        mutableStateOf(if (initialDestination != null && initialDestination != SettingsDestination.ROOT) 2L else 1L)
    }
    var lastTransitionIsPush by remember { mutableStateOf(true) }

    // Keep targetHostId valid when hosts change or global selected host switches
    LaunchedEffect(effectiveSelectedHostId, effectiveHosts) {
        val currentValid = targetHostId.takeIf { id ->
            id.isNotBlank() && effectiveHosts.any { it.hostId == id }
        }
        val next = currentValid
            ?: effectiveSelectedHostId?.takeIf { id -> effectiveHosts.any { it.hostId == id } }
            ?: effectiveHosts.firstOrNull()?.hostId.orEmpty()
        if (next != targetHostId) {
            targetHostId = next
            rootScopeEpoch += 1
        }
    }

    val resolvedHostId = remember(targetHostId, effectiveSelectedHostId, effectiveHosts) {
        targetHostId.takeIf { id -> id.isNotBlank() && effectiveHosts.any { it.hostId == id } }
            ?: effectiveSelectedHostId?.takeIf { id -> effectiveHosts.any { it.hostId == id } }
            ?: effectiveHosts.firstOrNull()?.hostId.orEmpty()
    }

    LaunchedEffect(store) {
        store?.refreshCloudSyncStatus()
    }

    LaunchedEffect(store, resolvedHostId) {
        val pushHost = resolvedHostId.ifBlank { effectiveSelectedHostId }
        if (!pushHost.isNullOrBlank()) {
            store?.refreshPushDevices(pushHost)
        }
    }

    fun pushDestination(
        destination: SettingsDestination,
        hostIdOverride: String = resolvedHostId,
        focusKey: String = "",
    ) {
        focusManager.clearFocus()
        lastTransitionIsPush = true
        val id = nextRouteSeq
        nextRouteSeq += 1L
        navStack = navStack + SettingsRoute(
            destination = destination,
            hostId = hostIdOverride,
            focusKey = focusKey,
            routeId = id,
        )
        haptics.perform(OrbitHapticTier.SELECTION)
    }

    fun popOrClose() {
        focusManager.clearFocus()
        if (navStack.isNotEmpty()) {
            lastTransitionIsPush = false
            navStack = navStack.dropLast(1)
            haptics.perform(OrbitHapticTier.SELECTION)
        } else if (searchQuery.isNotEmpty()) {
            searchQuery = ""
            haptics.perform(OrbitHapticTier.SELECTION)
        } else {
            haptics.perform(OrbitHapticTier.SELECTION)
            onDismiss()
        }
    }

    BackHandler(enabled = true) {
        popOrClose()
    }

    val currentRoute = navStack.lastOrNull() ?: SettingsRoute(
        destination = SettingsDestination.ROOT,
        hostId = "",
        routeId = 0L,
    )

    Surface(
        modifier = Modifier.fillMaxSize(),
        color = colors.groupedCanvas,
        contentColor = colors.fgPrimary,
    ) {
        AnimatedContent(
            targetState = currentRoute,
            modifier = Modifier.fillMaxSize(),
            contentKey = { it.routeId },
            transitionSpec = {
                if (reducedMotion) {
                    EnterTransition.None togetherWith ExitTransition.None
                } else if (lastTransitionIsPush) {
                    (slideInHorizontally(animationSpec = OrbitMotion.panelSpec(false)) { it } +
                        fadeIn(animationSpec = OrbitMotion.uiSpec(false))) togetherWith
                        (slideOutHorizontally(animationSpec = OrbitMotion.panelSpec(false)) { -it / 4 } +
                            fadeOut(animationSpec = OrbitMotion.exitSpec(false)))
                } else {
                    (slideInHorizontally(animationSpec = OrbitMotion.panelSpec(false)) { -it / 4 } +
                        fadeIn(animationSpec = OrbitMotion.uiSpec(false))) togetherWith
                        (slideOutHorizontally(animationSpec = OrbitMotion.panelSpec(false)) { it } +
                            fadeOut(animationSpec = OrbitMotion.exitSpec(false)))
                }
            },
            label = "orbit_settings_nav",
        ) { route ->
            when (route.destination) {
                SettingsDestination.ROOT -> {
                    SettingsRootScreen(
                        appearanceMode = appearanceMode,
                        stepDisplayMode = effectiveStepDisplayMode,
                        hosts = effectiveHosts,
                        resolvedHostId = resolvedHostId,
                        cloudSyncStatus = effectiveCloudSyncStatus,
                        liveUi = liveUi,
                        searchQuery = searchQuery,
                        onSearchQueryChange = { searchQuery = it },
                        onSelectTargetHost = { nextHost ->
                            if (nextHost != targetHostId) {
                                targetHostId = nextHost
                                rootScopeEpoch += 1
                                haptics.perform(OrbitHapticTier.SELECTION)
                            }
                        },
                        onNavigate = { dest, focusKey ->
                            if (dest == SettingsDestination.HOST_DETAIL) {
                                if (resolvedHostId.isNotBlank()) {
                                    pushDestination(SettingsDestination.HOST_DETAIL, resolvedHostId, focusKey)
                                } else {
                                    pushDestination(SettingsDestination.HOSTS, "", "hosts")
                                }
                            } else {
                                pushDestination(dest, resolvedHostId, focusKey)
                            }
                        },
                        onRefresh = {
                            store?.reloadFleet()
                            store?.refreshCloudSyncStatus()
                            val pushHost = resolvedHostId.ifBlank { effectiveSelectedHostId }
                            if (!pushHost.isNullOrBlank()) {
                                store?.refreshPushDevices(pushHost)
                            }
                        },
                        onClose = {
                            focusManager.clearFocus()
                            onDismiss()
                        },
                    )
                }

                SettingsDestination.GENERAL -> {
                    SettingsGeneralSubpage(
                        store = store,
                        liveUi = liveUi,
                        focusKey = route.focusKey,
                        onShowToast = onShowToast,
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.APPEARANCE -> {
                    SettingsAppearanceSubpage(
                        appearanceMode = appearanceMode,
                        stepDisplayMode = effectiveStepDisplayMode,
                        focusKey = route.focusKey,
                        onSelectAppearance = onSelectAppearance,
                        onSelectStepDisplayMode = { mode ->
                            if (onSelectStepDisplayMode != null) {
                                onSelectStepDisplayMode(mode)
                            } else {
                                store?.setStepDisplayMode(mode)
                            }
                        },
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.NOTIFICATIONS -> {
                    SettingsNotificationsSubpage(
                        store = store,
                        liveUi = liveUi,
                        hostId = route.hostId.ifBlank { resolvedHostId },
                        onShowToast = onShowToast,
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.HOSTS -> {
                    SettingsHostsSubpage(
                        store = store,
                        hosts = effectiveHosts,
                        selectedHostId = effectiveSelectedHostId,
                        onInspectHost = { hostId ->
                            pushDestination(SettingsDestination.HOST_DETAIL, hostId, "host_detail")
                        },
                        onPairNewHost = {
                            pushDestination(SettingsDestination.PAIR_HOST, resolvedHostId, "pair_host")
                        },
                        onShowToast = onShowToast,
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.HOST_DETAIL -> {
                    val detailHostId = route.hostId.ifBlank { resolvedHostId }
                    val hostCard = effectiveHosts.firstOrNull { it.hostId == detailHostId }
                    SettingsHostDetailSubpage(
                        store = store,
                        host = hostCard,
                        isActiveHost = hostCard != null && hostCard.hostId == effectiveSelectedHostId,
                        allHosts = effectiveHosts,
                        onReconnect = {
                            if (hostCard != null) onReconnectHost(hostCard.hostId)
                        },
                        onSwitchHost = {
                            if (hostCard != null) {
                                onSelectHost(hostCard.hostId)
                                targetHostId = hostCard.hostId
                                rootScopeEpoch += 1
                                popOrClose()
                            }
                        },
                        onSave = { customName, routeMode, endpoint, relay ->
                            if (hostCard != null) {
                                onSaveHostConfig(hostCard.hostId, customName, routeMode, endpoint, relay)
                            }
                        },
                        onRemove = {
                            if (hostCard != null) {
                                val removingLast = effectiveHosts.size <= 1
                                onRemoveHost(hostCard.hostId)
                                popOrClose()
                                if (removingLast) {
                                    onDismiss()
                                }
                            }
                        },
                        onShowToast = onShowToast,
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.PAIR_HOST -> {
                    if (store != null) {
                        SettingsPairHostSubpage(
                            store = store,
                            liveUi = liveUi,
                            focusKey = route.focusKey,
                            onPaired = { popOrClose() },
                            onBack = { popOrClose() },
                        )
                    } else {
                        LaunchedEffect(Unit) {
                            onDismiss()
                            onOpenPairHost()
                        }
                    }
                }

                SettingsDestination.CLOUD_SYNC -> {
                    SettingsCloudSyncSubpage(
                        store = store,
                        liveUi = liveUi,
                        fallbackStatus = effectiveCloudSyncStatus,
                        onOpenExternalCloudSync = {
                            onDismiss()
                            onOpenCloudSync()
                        },
                        onShowToast = onShowToast,
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.ARCHIVED_SESSIONS -> {
                    SettingsArchivedSessionsSubpage(
                        store = store,
                        liveUi = liveUi,
                        hosts = effectiveHosts,
                        onRestoreAndOpenComplete = { onDismiss() },
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.AGENTS_MODELS -> {
                    SettingsAgentsModelsSubpage(
                        store = store,
                        liveUi = liveUi,
                        hostId = route.hostId.ifBlank { resolvedHostId },
                        rootEpoch = rootScopeEpoch,
                        onShowToast = onShowToast,
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.PERMISSIONS_GUARDIAN -> {
                    SettingsPermissionsGuardianSubpage(
                        store = store,
                        liveUi = liveUi,
                        hostId = route.hostId.ifBlank { resolvedHostId },
                        rootEpoch = rootScopeEpoch,
                        onShowToast = onShowToast,
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.USAGE_QUOTAS -> {
                    SettingsUsageQuotasSubpage(
                        store = store,
                        liveUi = liveUi,
                        hostId = route.hostId.ifBlank { resolvedHostId },
                        rootEpoch = rootScopeEpoch,
                        fallbackQuotas = effectiveQuotas,
                        onRefreshQuotasFallback = onRefreshQuotas,
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.MCP -> {
                    SettingsMcpSubpage(
                        store = store,
                        liveUi = liveUi,
                        hostId = route.hostId.ifBlank { resolvedHostId },
                        rootEpoch = rootScopeEpoch,
                        onShowToast = onShowToast,
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.SKILLS -> {
                    SettingsSkillsSubpage(
                        store = store,
                        liveUi = liveUi,
                        hostId = route.hostId.ifBlank { resolvedHostId },
                        rootEpoch = rootScopeEpoch,
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.MEMORY -> {
                    SettingsMemorySubpage(
                        store = store,
                        liveUi = liveUi,
                        hostId = route.hostId.ifBlank { resolvedHostId },
                        rootEpoch = rootScopeEpoch,
                        onShowToast = onShowToast,
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.PLUGINS -> {
                    SettingsPluginsSubpage(
                        store = store,
                        hostId = route.hostId.ifBlank { resolvedHostId },
                        rootEpoch = rootScopeEpoch,
                        onShowToast = onShowToast,
                        onBack = { popOrClose() },
                    )
                }

                SettingsDestination.SANDBOX -> {
                    SettingsSandboxSubpage(
                        store = store,
                        hostId = route.hostId.ifBlank { resolvedHostId },
                        rootEpoch = rootScopeEpoch,
                        onBack = { popOrClose() },
                    )
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Settings Root Screen (4 Groups + Trilingual Search + Multi-Host Scope)
// ---------------------------------------------------------------------------

@Composable
private fun SettingsRootScreen(
    appearanceMode: OrbitAppearanceMode,
    stepDisplayMode: FfiStepDisplayMode,
    hosts: List<FfiHostCard>,
    resolvedHostId: String,
    cloudSyncStatus: FfiCloudSyncStatus?,
    liveUi: OrbitUiState?,
    searchQuery: String,
    onSearchQueryChange: (String) -> Unit,
    onSelectTargetHost: (String) -> Unit,
    onNavigate: (SettingsDestination, String) -> Unit,
    onRefresh: suspend () -> Unit,
    onClose: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val configuration = LocalConfiguration.current
    val context = LocalContext.current
    val haptics = rememberOrbitHaptics()
    val locale = remember(configuration) {
        configuration.locales[0] ?: Locale.getDefault()
    }

    val compactHostLabels = remember(hosts) {
        hosts.associate { host -> host.hostId to formatCompactHostCardLabel(host, hosts) }
    }
    val searchHits = remember(searchQuery) { searchOrbitSettings(searchQuery) }

    val themeSummary = when (appearanceMode) {
        OrbitAppearanceMode.SYSTEM -> stringResource(R.string.w2_settings_appearance_system)
        OrbitAppearanceMode.LIGHT -> stringResource(R.string.w2_settings_appearance_light)
        OrbitAppearanceMode.DARK -> stringResource(R.string.w2_settings_appearance_dark)
    }
    val stepDisplaySummary = when (stepDisplayMode) {
        FfiStepDisplayMode.ALWAYS_COLLAPSED -> stringResource(R.string.w2_settings_step_display_always_collapsed)
        FfiStepDisplayMode.EXPAND_ACTIVE -> stringResource(R.string.w2_settings_step_display_expand_active)
        FfiStepDisplayMode.ALWAYS_EXPANDED -> stringResource(R.string.w2_settings_step_display_always_expanded)
    }
    val appearanceSummary = "$themeSummary · $stepDisplaySummary"

    val savedDefaultModeOverride by OrbitDefaultPermissionModeFlow.collectAsStateWithLifecycle()
    val normalizedDefaultMode = remember(savedDefaultModeOverride, liveUi?.composer?.mode, context) {
        val mode = savedDefaultModeOverride
            ?: if (hasSavedDefaultPermissionMode(context)) {
                loadSavedDefaultPermissionMode(context)
            } else {
                liveUi?.composer?.mode ?: loadSavedDefaultPermissionMode(context)
            }
        OrbitFormatters.normalizeSessionMode(mode)
    }
    val generalSummary = when (normalizedDefaultMode) {
        FfiSessionMode.Default, FfiSessionMode.Plan -> stringResource(R.string.w2_settings_mode_default)
        FfiSessionMode.Auto -> stringResource(R.string.w2_settings_mode_auto)
        FfiSessionMode.AcceptEdits -> stringResource(R.string.w2_settings_mode_accept_edits)
        FfiSessionMode.FullAccess -> stringResource(R.string.w2_settings_mode_full_access)
        is FfiSessionMode.Custom -> normalizedDefaultMode.name
    }

    val notificationsEnabled = liveUi?.pushDevicesSnapshot?.preferences?.enabled
        ?: remember(context) {
            dev.orbit.android.notifications.OrbitNotificationHelper.hasNotificationPermission(context)
        }
    val notificationsSummary = stringResource(
        if (notificationsEnabled) R.string.w2_settings_state_enabled else R.string.w2_settings_state_off,
    )

    val cloudSyncSummary = when (cloudSyncStatus?.state) {
        FfiCloudSyncState.READY -> stringResource(R.string.w2_settings_sync_connected)
        FfiCloudSyncState.LOCKED -> stringResource(R.string.w2_settings_sync_locked)
        FfiCloudSyncState.SYNCING -> stringResource(R.string.w2_settings_sync_syncing)
        FfiCloudSyncState.ERROR -> stringResource(R.string.w2_settings_sync_error)
        else -> stringResource(R.string.w2_settings_sync_not_connected)
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas)
            .imePadding()
            .navigationBarsPadding(),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_settings_title),
            onBack = onClose,
            backContentDescription = stringResource(R.string.w2_settings_close),
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "settings_root::$resolvedHostId",
            onRefresh = onRefresh,
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth(),
        ) {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.TopCenter,
            ) {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxSize()
                        .widthIn(max = 740.dp),
                    contentPadding = PaddingValues(
                        start = OrbitSpacing.lg,
                        end = OrbitSpacing.lg,
                        top = OrbitSpacing.xs,
                        bottom = OrbitSpacing.xl,
                    ),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    // Trilingual Search Bar (H-52: concise placeholder + unclipped full-height caret)
                    item(key = "settings_search_bar") {
                        SettingsSearchBar(
                            query = searchQuery,
                            onQueryChange = onSearchQueryChange,
                            onClear = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onSearchQueryChange("")
                            },
                        )
                    }

                    if (searchQuery.trim().isNotEmpty()) {
                        if (searchHits.isEmpty()) {
                            item(key = "settings_search_empty") {
                                OrbitGroupedInsetCard(
                                    modifier = Modifier.padding(top = OrbitSpacing.sm),
                                    contentPadding = PaddingValues(OrbitSpacing.xl),
                                ) {
                                    Column(
                                        modifier = Modifier.fillMaxWidth(),
                                        horizontalAlignment = Alignment.CenterHorizontally,
                                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_settings_search_empty),
                                            style = typography.subhead,
                                            color = colors.fgTertiary,
                                        )
                                        OrbitCompactActionPill(
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                onSearchQueryChange("")
                                            },
                                            containerColor = colors.subtleFill,
                                            horizontalPadding = OrbitSpacing.md,
                                            verticalPadding = 7.dp,
                                        ) {
                                            Text(
                                                text = stringResource(R.string.w2_settings_search_clear),
                                                style = typography.metaSemiBold,
                                                color = colors.primary,
                                            )
                                        }
                                    }
                                }
                            }
                        } else {
                            item(key = "settings_search_results") {
                                OrbitGroupedInsetCard(
                                    modifier = Modifier.padding(top = OrbitSpacing.xs),
                                ) {
                                    searchHits.forEachIndexed { idx, hit ->
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = 54.dp)
                                                .clickable(role = Role.Button) {
                                                    onNavigate(hit.entry.destination, hit.entry.focusKey)
                                                }
                                                .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            Column(
                                                modifier = Modifier.weight(1f),
                                                verticalArrangement = Arrangement.spacedBy(2.dp),
                                            ) {
                                                Text(
                                                    text = localizeSearchTitle(hit.entry, locale),
                                                    style = typography.subheadMedium,
                                                    color = colors.fgPrimary,
                                                    maxLines = 2,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                                Text(
                                                    text = localizeSearchGroup(hit.entry, locale),
                                                    style = typography.meta,
                                                    color = colors.fgTertiary,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.ChevronRight,
                                                contentDescription = null,
                                                tint = colors.fgTertiary,
                                                size = 14.dp,
                                            )
                                        }
                                        if (idx < searchHits.lastIndex) {
                                            OrbitSettingsCardDivider()
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        // Multi-Host Scope Selector (shown when fleet has 2+ hosts)
                        if (hosts.size > 1) {
                            item(key = "settings_host_scope") {
                                Column(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(top = OrbitSpacing.xs),
                                    verticalArrangement = Arrangement.spacedBy(2.dp),
                                ) {
                                    Text(
                                        text = stringResource(R.string.w2_settings_target_host),
                                        style = typography.metaMedium,
                                        color = colors.fgTertiary,
                                        modifier = Modifier
                                            .padding(horizontal = OrbitSpacing.xs)
                                            .semantics { heading() },
                                    )
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .selectableGroup()
                                            .horizontalScroll(rememberScrollState()),
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                    ) {
                                        hosts.forEach { host ->
                                            val selected = host.hostId == resolvedHostId
                                            val label = compactHostLabels[host.hostId]
                                                ?: formatCompactHostCardLabel(host, hosts)
                                            OrbitCompactActionPill(
                                                onClick = { onSelectTargetHost(host.hostId) },
                                                selected = selected,
                                                role = Role.RadioButton,
                                                containerColor = if (selected) colors.primary else colors.elevated,
                                                borderColor = if (selected) colors.primary else colors.hairline,
                                                minVisualHeight = 34.dp,
                                                horizontalPadding = OrbitSpacing.md,
                                                verticalPadding = 6.dp,
                                                contentSpacing = 6.dp,
                                            ) {
                                                Box(
                                                    modifier = Modifier
                                                        .size(6.dp)
                                                        .clip(CircleShape)
                                                        .background(hostConnectionDotColor(host.connectionState, colors)),
                                                )
                                                Text(
                                                    text = label,
                                                    style = if (selected) typography.metaSemiBold else typography.metaMedium,
                                                    color = if (selected) colors.onPrimary else colors.fgSecondary,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.MiddleEllipsis,
                                                    modifier = Modifier.widthIn(max = 180.dp),
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        // Group 1: Preferences
                        item(key = "group_preferences") {
                            Column(
                                modifier = Modifier.padding(top = OrbitSpacing.sm),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_settings_group_preferences),
                                    modifier = Modifier.semantics { heading() },
                                )
                                OrbitGroupedInsetCard {
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.Settings2,
                                        title = stringResource(R.string.w2_settings_item_general),
                                        subtitle = generalSummary,
                                        onClick = { onNavigate(SettingsDestination.GENERAL, "general") },
                                    )
                                    OrbitSettingsInsetDivider()
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.Palette,
                                        title = stringResource(R.string.w2_settings_item_appearance),
                                        subtitle = appearanceSummary,
                                        onClick = { onNavigate(SettingsDestination.APPEARANCE, "appearance") },
                                    )
                                    OrbitSettingsInsetDivider()
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.Bell,
                                        title = stringResource(R.string.w2_settings_item_notifications),
                                        subtitle = notificationsSummary,
                                        onClick = { onNavigate(SettingsDestination.NOTIFICATIONS, "notifications") },
                                    )
                                }
                            }
                        }

                        // Group 2: Fleet & Sync
                        item(key = "group_fleet_sync") {
                            val archivedCount = liveUi?.totalArchivedAgentsCount ?: 0
                            val archivedSummary = when (archivedCount) {
                                0 -> stringResource(R.string.w2_archived_summary_empty)
                                1 -> stringResource(R.string.w2_archived_summary_one)
                                else -> stringResource(R.string.w2_archived_summary_many, archivedCount)
                            }
                            Column(
                                modifier = Modifier.padding(top = OrbitSpacing.md),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_settings_group_fleet_sync),
                                    modifier = Modifier.semantics { heading() },
                                )
                                OrbitGroupedInsetCard {
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.Server,
                                        title = stringResource(R.string.w2_settings_item_hosts),
                                        subtitle = stringResource(R.string.w2_settings_hosts_count_summary, hosts.size),
                                        onClick = { onNavigate(SettingsDestination.HOSTS, "hosts") },
                                    )
                                    OrbitSettingsInsetDivider()
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.Cloud,
                                        title = stringResource(R.string.w2_settings_item_cloud_sync),
                                        subtitle = cloudSyncSummary,
                                        onClick = { onNavigate(SettingsDestination.CLOUD_SYNC, "cloud_sync") },
                                    )
                                    OrbitSettingsInsetDivider()
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.Archive,
                                        title = stringResource(R.string.nav_archived),
                                        subtitle = archivedSummary,
                                        onClick = { onNavigate(SettingsDestination.ARCHIVED_SESSIONS, "archived_sessions") },
                                    )
                                }
                            }
                        }

                        // Group 3: Agents & Safety (Personal Agent & Mesh pruned per H-54)
                        item(key = "group_agents_safety") {
                            Column(
                                modifier = Modifier.padding(top = OrbitSpacing.md),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_settings_group_agents_safety),
                                    modifier = Modifier.semantics { heading() },
                                )
                                OrbitGroupedInsetCard {
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.Cpu,
                                        title = stringResource(R.string.w2_settings_item_agents_models),
                                        subtitle = stringResource(R.string.w2_settings_agents_models_subtitle),
                                        onClick = { onNavigate(SettingsDestination.AGENTS_MODELS, "agents_models") },
                                    )
                                    OrbitSettingsInsetDivider()
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.ShieldCheck,
                                        title = stringResource(R.string.w2_settings_item_permissions_guardian),
                                        subtitle = stringResource(R.string.w2_settings_permissions_subtitle),
                                        onClick = {
                                            onNavigate(SettingsDestination.PERMISSIONS_GUARDIAN, "permissions_guardian")
                                        },
                                    )
                                    OrbitSettingsInsetDivider()
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.BarChart3,
                                        title = stringResource(R.string.w2_settings_item_usage_quotas),
                                        subtitle = stringResource(R.string.w2_settings_usage_subtitle),
                                        onClick = { onNavigate(SettingsDestination.USAGE_QUOTAS, "usage_quotas") },
                                    )
                                }
                            }
                        }

                        // Group 4: Context & Extensions
                        item(key = "group_context_extensions") {
                            Column(
                                modifier = Modifier.padding(top = OrbitSpacing.md),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_settings_group_context_extensions),
                                    modifier = Modifier.semantics { heading() },
                                )
                                OrbitGroupedInsetCard {
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.Plug,
                                        title = stringResource(R.string.w2_settings_item_mcp),
                                        subtitle = stringResource(R.string.w2_settings_mcp_subtitle),
                                        onClick = { onNavigate(SettingsDestination.MCP, "mcp") },
                                    )
                                    OrbitSettingsInsetDivider()
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.BookOpen,
                                        title = stringResource(R.string.w2_settings_item_skills),
                                        subtitle = stringResource(R.string.w2_settings_skills_subtitle),
                                        onClick = { onNavigate(SettingsDestination.SKILLS, "skills") },
                                    )
                                    OrbitSettingsInsetDivider()
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.Brain,
                                        title = stringResource(R.string.w2_settings_item_memory),
                                        subtitle = stringResource(R.string.w2_settings_memory_subtitle),
                                        onClick = { onNavigate(SettingsDestination.MEMORY, "memory") },
                                    )
                                    OrbitSettingsInsetDivider()
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.Puzzle,
                                        title = stringResource(R.string.w2_settings_item_plugins),
                                        subtitle = stringResource(R.string.w2_settings_plugins_subtitle),
                                        onClick = { onNavigate(SettingsDestination.PLUGINS, "plugins") },
                                    )
                                    OrbitSettingsInsetDivider()
                                    OrbitSettingsNavRow(
                                        iconRes = OrbitLucideIcons.Lock,
                                        title = stringResource(R.string.w2_settings_item_sandbox),
                                        subtitle = stringResource(R.string.w2_settings_sandbox_subtitle),
                                        onClick = { onNavigate(SettingsDestination.SANDBOX, "sandbox") },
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
private fun SettingsSearchBar(
    query: String,
    onQueryChange: (String) -> Unit,
    onClear: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val shape = RoundedCornerShape(14.dp)
    val placeholderText = stringResource(R.string.w2_settings_search_placeholder)

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitSpacing.touchTarget)
            .clip(shape)
            .background(colors.elevated, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape)
            .padding(
                start = OrbitSpacing.md,
                end = if (query.isNotEmpty()) 0.dp else OrbitSpacing.md,
            ),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        OrbitLucideIcon(
            iconRes = OrbitLucideIcons.Search,
            contentDescription = null,
            tint = colors.fgTertiary,
            size = 16.dp,
        )
        Box(
            modifier = Modifier
                .weight(1f)
                .padding(vertical = 8.dp)
                .heightIn(min = 32.dp),
            contentAlignment = Alignment.CenterStart,
        ) {
            if (query.isEmpty()) {
                Text(
                    text = placeholderText,
                    style = typography.subhead,
                    color = colors.fgTertiary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            BasicTextField(
                value = query,
                onValueChange = onQueryChange,
                singleLine = true,
                textStyle = typography.subhead.copy(color = colors.fgPrimary),
                cursorBrush = SolidColor(colors.primary),
                modifier = Modifier
                    .fillMaxWidth()
                    .semantics { contentDescription = placeholderText },
            )
        }
        if (query.isNotEmpty()) {
            IconButton(onClick = onClear) {
                Box(
                    modifier = Modifier
                        .size(28.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill, CircleShape),
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.X,
                        contentDescription = stringResource(R.string.w2_settings_search_clear),
                        tint = colors.fgSecondary,
                        size = 13.dp,
                    )
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Shared Settings & Automations Full-Screen Primitives
// ---------------------------------------------------------------------------

private val OrbitCompactPillRipple = ripple(bounded = true)

@Composable
internal fun orbitSettingsSwitchColors(colors: OrbitColors = OrbitTheme.colors): SwitchColors =
    SwitchDefaults.colors(
        checkedTrackColor = colors.primary,
        checkedThumbColor = colors.onPrimary,
        checkedBorderColor = colors.primary,
        uncheckedTrackColor = colors.subtleFill,
        uncheckedThumbColor = colors.fgSecondary,
        uncheckedBorderColor = colors.borderDefault,
        disabledCheckedTrackColor = colors.primary.copy(alpha = 0.38f),
        disabledCheckedThumbColor = colors.onPrimary.copy(alpha = 0.72f),
        disabledCheckedBorderColor = Color.Transparent,
        disabledUncheckedTrackColor = colors.subtleFill.copy(alpha = 0.55f),
        disabledUncheckedThumbColor = colors.fgTertiary.copy(alpha = 0.65f),
        disabledUncheckedBorderColor = colors.hairline,
    )

@Composable
internal fun orbitSettingsPrimaryButtonColors(colors: OrbitColors = OrbitTheme.colors): ButtonColors =
    ButtonDefaults.buttonColors(
        containerColor = colors.primary,
        contentColor = colors.onPrimary,
        disabledContainerColor = colors.subtleFill,
        disabledContentColor = colors.fgTertiary,
    )

/**
 * Compact monochrome capsule control backed by a guaranteed `48.dp` Material 3 touch target
 * and bounded circular ripple on the visual pill.
 */
@Composable
internal fun OrbitCompactActionPill(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    selected: Boolean? = null,
    role: Role = Role.Button,
    containerColor: Color = OrbitTheme.colors.subtleFill,
    borderColor: Color? = null,
    fillMaxWidth: Boolean = false,
    minVisualHeight: Dp = 32.dp,
    horizontalPadding: Dp = 12.dp,
    verticalPadding: Dp = 6.dp,
    contentSpacing: Dp = 4.dp,
    content: @Composable RowScope.() -> Unit,
) {
    val interactionSource = remember { MutableInteractionSource() }
    val interactiveModifier = if (selected != null) {
        Modifier.selectable(
            selected = selected,
            interactionSource = interactionSource,
            indication = null,
            enabled = enabled,
            role = role,
            onClick = onClick,
        )
    } else {
        Modifier.clickable(
            interactionSource = interactionSource,
            indication = null,
            enabled = enabled,
            role = role,
            onClick = onClick,
        )
    }

    Box(
        modifier = modifier
            .heightIn(min = OrbitSpacing.touchTarget)
            .widthIn(min = OrbitSpacing.touchTarget)
            .then(interactiveModifier),
        contentAlignment = Alignment.Center,
    ) {
        Row(
            modifier = Modifier
                .then(if (fillMaxWidth) Modifier.fillMaxWidth() else Modifier)
                .heightIn(min = minVisualHeight)
                .clip(CircleShape)
                .background(containerColor, CircleShape)
                .then(
                    if (borderColor != null) {
                        Modifier.border(OrbitSpacing.hairline, borderColor, CircleShape)
                    } else {
                        Modifier
                    },
                )
                .indication(interactionSource, OrbitCompactPillRipple)
                .padding(horizontal = horizontalPadding, vertical = verticalPadding),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(contentSpacing, Alignment.CenterHorizontally),
            content = content,
        )
    }
}

@Composable
internal fun OrbitSettingsTopBar(
    title: String,
    onBack: () -> Unit,
    backContentDescription: String = stringResource(R.string.w2_settings_back),
    trailing: (@Composable () -> Unit)? = null,
    titleOverflow: TextOverflow = TextOverflow.Ellipsis,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .background(colors.groupedCanvas)
            .statusBarsPadding()
            .heightIn(min = OrbitSpacing.topBarHeight)
            .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.xs),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        FilledTonalIconButton(
            onClick = onBack,
            shape = CircleShape,
            colors = IconButtonDefaults.filledTonalIconButtonColors(
                containerColor = colors.elevated,
                contentColor = colors.fgPrimary,
            ),
        ) {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.ChevronLeft,
                contentDescription = backContentDescription,
                tint = colors.fgPrimary,
                size = 18.dp,
            )
        }

        Text(
            text = title,
            style = typography.title,
            color = colors.fgPrimary,
            maxLines = 1,
            overflow = titleOverflow,
            modifier = Modifier
                .weight(1f)
                .semantics { heading() },
        )

        if (trailing != null) {
            trailing()
        }
    }
}

@Composable
internal fun OrbitSettingsNavRow(
    @DrawableRes iconRes: Int,
    title: String,
    subtitle: String? = null,
    onClick: () -> Unit,
    trailing: (@Composable () -> Unit)? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = if (subtitle.isNullOrBlank()) OrbitSpacing.touchTarget else 56.dp)
            .clickable(role = Role.Button, onClick = onClick)
            .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
    ) {
        Box(
            modifier = Modifier.size(22.dp),
            contentAlignment = Alignment.Center,
        ) {
            OrbitLucideIcon(
                iconRes = iconRes,
                contentDescription = null,
                tint = colors.fgPrimary,
                size = 17.dp,
            )
        }
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = title,
                style = typography.subheadMedium,
                color = colors.fgPrimary,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            if (!subtitle.isNullOrBlank()) {
                Text(
                    text = subtitle,
                    style = typography.meta,
                    color = colors.fgTertiary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        if (trailing != null) {
            trailing()
        }
        OrbitLucideIcon(
            iconRes = OrbitLucideIcons.ChevronRight,
            contentDescription = null,
            tint = colors.fgTertiary,
            size = 14.dp,
        )
    }
}

@Composable
internal fun OrbitSettingsInsetDivider(startPaddingDp: Int = 50) {
    HorizontalDivider(
        thickness = OrbitSpacing.hairline,
        color = OrbitTheme.colors.hairline,
        modifier = Modifier.padding(start = startPaddingDp.dp, end = OrbitSpacing.lg),
    )
}

@Composable
internal fun OrbitSettingsCardDivider() {
    HorizontalDivider(
        thickness = OrbitSpacing.hairline,
        color = OrbitTheme.colors.hairline,
        modifier = Modifier.padding(horizontal = OrbitSpacing.lg),
    )
}

@Composable
internal fun OrbitSettingsToggleRow(
    title: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    subtitle: String? = null,
    enabled: Boolean = true,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = if (subtitle.isNullOrBlank()) OrbitSpacing.touchTarget else 56.dp)
            .toggleable(
                value = checked,
                enabled = enabled,
                role = Role.Switch,
                onValueChange = { next ->
                    haptics.perform(OrbitHapticTier.SELECTION)
                    onCheckedChange(next)
                },
            )
            .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
    ) {
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = title,
                style = typography.subheadMedium,
                color = if (enabled) colors.fgPrimary else colors.fgTertiary,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            if (!subtitle.isNullOrBlank()) {
                Text(
                    text = subtitle,
                    style = typography.meta,
                    color = colors.fgTertiary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        Switch(
            checked = checked,
            enabled = enabled,
            onCheckedChange = null,
            colors = orbitSettingsSwitchColors(colors),
        )
    }
}

@Composable
internal fun OrbitSettingsChoiceRow(
    title: String,
    selected: Boolean,
    onClick: () -> Unit,
    subtitle: String? = null,
    subtitleMaxLines: Int = 2,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = if (subtitle.isNullOrBlank()) OrbitSpacing.touchTarget else 56.dp)
            .selectable(
                selected = selected,
                role = Role.RadioButton,
                onClick = onClick,
            )
            .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = title,
                style = if (selected) typography.subheadSemiBold else typography.subheadMedium,
                color = colors.fgPrimary,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            if (!subtitle.isNullOrBlank()) {
                Text(
                    text = subtitle,
                    style = typography.meta,
                    color = colors.fgTertiary,
                    maxLines = subtitleMaxLines,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        if (selected) {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.Check,
                contentDescription = null,
                tint = colors.primary,
                size = 16.dp,
            )
        }
    }
}

@Composable
internal fun OrbitSettingsKeyValueRow(
    label: String,
    value: String,
    valueColor: Color = OrbitTheme.colors.fgTertiary,
    onClick: (() -> Unit)? = null,
    labelStyle: TextStyle = OrbitTheme.typography.subhead,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val rowModifier = Modifier
        .fillMaxWidth()
        .heightIn(min = OrbitSpacing.touchTarget)
        .then(if (onClick != null) Modifier.clickable(role = Role.Button, onClick = onClick) else Modifier)
        .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp)

    Layout(
        modifier = rowModifier,
        content = {
            Text(
                text = label,
                style = labelStyle,
                color = colors.fgPrimary,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                text = value,
                style = typography.code,
                color = valueColor,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                textAlign = TextAlign.End,
            )
        },
    ) { measurables, constraints ->
        val gapPx = OrbitSpacing.md.roundToPx()
        val labelMeasurable = measurables.getOrNull(0)
        val valueMeasurable = measurables.getOrNull(1)
        if (labelMeasurable == null || valueMeasurable == null) {
            val single = labelMeasurable?.measure(constraints.copy(minWidth = 0, minHeight = 0))
            val width = (single?.width ?: 0).coerceIn(constraints.minWidth, constraints.maxWidth)
            val height = (single?.height ?: 0).coerceIn(constraints.minHeight, constraints.maxHeight)
            layout(width, height) {
                single?.placeRelative(0, (height - single.height) / 2)
            }
        } else if (!constraints.hasBoundedWidth) {
            val loose = constraints.copy(minWidth = 0, minHeight = 0)
            val labelPlaceable = labelMeasurable.measure(loose)
            val valuePlaceable = valueMeasurable.measure(loose)
            val width = (labelPlaceable.width + gapPx + valuePlaceable.width)
                .coerceAtLeast(constraints.minWidth)
            val height = maxOf(labelPlaceable.height, valuePlaceable.height)
                .coerceIn(constraints.minHeight, constraints.maxHeight)
            layout(width, height) {
                labelPlaceable.placeRelative(0, (height - labelPlaceable.height) / 2)
                valuePlaceable.placeRelative(
                    x = labelPlaceable.width + gapPx,
                    y = (height - valuePlaceable.height) / 2,
                )
            }
        } else {
            val totalWidth = constraints.maxWidth
            val available = (totalWidth - gapPx).coerceAtLeast(0)
            val labelNatural = labelMeasurable.maxIntrinsicWidth(Constraints.Infinity)
            val valueNatural = valueMeasurable.maxIntrinsicWidth(Constraints.Infinity)
            val half = available / 2
            val labelPlaceable: Placeable
            val valuePlaceable: Placeable
            if (labelNatural + valueNatural <= available) {
                labelPlaceable = labelMeasurable.measure(
                    constraints.copy(
                        minWidth = 0,
                        maxWidth = (available - valueNatural).coerceAtLeast(0),
                        minHeight = 0,
                    ),
                )
                valuePlaceable = valueMeasurable.measure(
                    constraints.copy(
                        minWidth = 0,
                        maxWidth = (available - labelPlaceable.width).coerceAtLeast(0),
                        minHeight = 0,
                    ),
                )
            } else if (labelNatural <= half) {
                labelPlaceable = labelMeasurable.measure(
                    constraints.copy(minWidth = 0, maxWidth = half, minHeight = 0),
                )
                valuePlaceable = valueMeasurable.measure(
                    constraints.copy(
                        minWidth = 0,
                        maxWidth = (available - labelPlaceable.width).coerceAtLeast(0),
                        minHeight = 0,
                    ),
                )
            } else if (valueNatural <= half) {
                valuePlaceable = valueMeasurable.measure(
                    constraints.copy(minWidth = 0, maxWidth = half, minHeight = 0),
                )
                labelPlaceable = labelMeasurable.measure(
                    constraints.copy(
                        minWidth = 0,
                        maxWidth = (available - valuePlaceable.width).coerceAtLeast(0),
                        minHeight = 0,
                    ),
                )
            } else {
                val valueBudget = (available * 0.48f).toInt()
                valuePlaceable = valueMeasurable.measure(
                    constraints.copy(minWidth = 0, maxWidth = valueBudget, minHeight = 0),
                )
                labelPlaceable = labelMeasurable.measure(
                    constraints.copy(
                        minWidth = 0,
                        maxWidth = (available - valuePlaceable.width).coerceAtLeast(0),
                        minHeight = 0,
                    ),
                )
            }
            val height = maxOf(labelPlaceable.height, valuePlaceable.height)
                .coerceIn(constraints.minHeight, constraints.maxHeight)
            layout(totalWidth, height) {
                labelPlaceable.placeRelative(0, (height - labelPlaceable.height) / 2)
                valuePlaceable.placeRelative(
                    x = (totalWidth - valuePlaceable.width).coerceAtLeast(0),
                    y = (height - valuePlaceable.height) / 2,
                )
            }
        }
    }
}

@Composable
internal fun OrbitSettingsTextFieldRow(
    label: String,
    placeholder: String,
    value: String,
    isMono: Boolean = false,
    onValueChange: (String) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val textStyle = if (isMono) typography.code else typography.subhead

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(
            text = label,
            style = typography.metaMedium,
            color = colors.fgSecondary,
        )
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 32.dp),
            contentAlignment = Alignment.CenterStart,
        ) {
            if (value.isEmpty()) {
                Text(
                    text = placeholder,
                    style = textStyle,
                    color = colors.fgTertiary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            BasicTextField(
                value = value,
                onValueChange = onValueChange,
                singleLine = true,
                textStyle = textStyle.copy(color = colors.fgPrimary),
                cursorBrush = SolidColor(colors.primary),
                modifier = Modifier
                    .fillMaxWidth()
                    .semantics { contentDescription = label },
            )
        }
    }
}

@Composable
internal fun OrbitSettingsHighlightCard(
    highlighted: Boolean,
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    val colors = OrbitTheme.colors
    val reducedMotion = rememberReducedMotionEnabled()
    var activeHighlight by remember(highlighted) { mutableStateOf(highlighted) }

    LaunchedEffect(highlighted) {
        if (highlighted) {
            activeHighlight = true
            delay(1_200L)
            activeHighlight = false
        }
    }

    val ringColor by animateColorAsState(
        targetValue = if (activeHighlight) colors.info else Color.Transparent,
        animationSpec = OrbitMotion.uiSpec(reducedMotion),
        label = "settings_focus_ring",
    )

    Box(
        modifier = modifier
            .fillMaxWidth()
            .then(
                if (ringColor.alpha > 0.01f) {
                    Modifier.border(1.5.dp, ringColor, RoundedCornerShape(15.dp))
                } else {
                    Modifier
                }
            ),
    ) {
        content()
    }
}

@Composable
internal fun OrbitSettingsLoadingCard(
    text: String = stringResource(R.string.w2_settings_loading),
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.lg)) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            CircularProgressIndicator(
                modifier = Modifier.size(16.dp),
                strokeWidth = 2.dp,
                color = colors.fgSecondary,
            )
            Text(
                text = text,
                style = typography.subhead,
                color = colors.fgTertiary,
            )
        }
    }
}

@Composable
internal fun OrbitSettingsMessageCard(
    text: String,
    isError: Boolean = false,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.lg)) {
        Text(
            text = text,
            style = if (isError) typography.meta else typography.subhead,
            color = if (isError) colors.dangerRemoved else colors.fgTertiary,
        )
    }
}

@Composable
internal fun OrbitSettingsBadgePill(
    label: String,
    color: Color,
    backgroundColor: Color = color.copy(alpha = 0.14f),
) {
    Box(
        modifier = Modifier
            .clip(CircleShape)
            .background(backgroundColor, CircleShape)
            .padding(horizontal = 8.dp, vertical = 2.dp),
    ) {
        Text(
            text = label,
            style = OrbitTheme.typography.metaSemiBold,
            color = color,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

@Composable
private fun QuotaSlotBadge(isDefaultSlot: Boolean, slotBadgeText: String) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Box(
        modifier = Modifier
            .clip(RoundedCornerShape(4.dp))
            .background(colors.subtleFill)
            .padding(horizontal = 6.dp, vertical = 2.dp),
    ) {
        Text(
            text = if (isDefaultSlot) {
                stringResource(R.string.w2_settings_usage_default_slot)
            } else {
                slotBadgeText
            },
            style = typography.metaMedium,
            color = colors.fgTertiary,
            maxLines = 1,
            softWrap = false,
        )
    }
}

@Composable
private fun localizedQuotaWindowLabel(kind: MobileQuotaWindowKind, fallback: String): String =
    when (kind) {
        MobileQuotaWindowKind.FIVE_HOUR -> stringResource(R.string.w2_settings_usage_window_five_hour)
        MobileQuotaWindowKind.WEEKLY -> stringResource(R.string.w2_settings_usage_window_weekly)
        MobileQuotaWindowKind.WEEKLY_OPUS -> stringResource(R.string.w2_settings_usage_window_weekly_opus)
        MobileQuotaWindowKind.RATE_LIMIT -> stringResource(R.string.w2_settings_usage_window_rate_limit)
        MobileQuotaWindowKind.CUSTOM -> fallback
    }

@Composable
private fun localizedQuotaErrorSummary(category: MobileQuotaErrorCategory): String =
    when (category) {
        MobileQuotaErrorCategory.AUTH_EXPIRED ->
            stringResource(R.string.w2_settings_usage_error_auth_expired)
        MobileQuotaErrorCategory.RATE_LIMITED ->
            stringResource(R.string.w2_settings_usage_error_rate_limited)
        MobileQuotaErrorCategory.TIMEOUT ->
            stringResource(R.string.w2_settings_usage_error_timeout)
        MobileQuotaErrorCategory.BUSY ->
            stringResource(R.string.w2_settings_usage_error_busy)
        MobileQuotaErrorCategory.UNAVAILABLE ->
            stringResource(R.string.w2_settings_usage_error_unavailable)
        MobileQuotaErrorCategory.GENERIC ->
            stringResource(R.string.w2_settings_usage_error_generic)
    }

@Composable
internal fun ProjectedProviderQuotaBlock(quota: MobileProviderQuotaVm) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(OrbitSpacing.lg),
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            Row(
                modifier = Modifier.weight(1f),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                OrbitProviderIcon(provider = quota.provider, size = 16.dp)

                Text(
                    text = quota.providerLabel,
                    style = typography.subheadSemiBold,
                    color = colors.fgPrimary,
                    maxLines = 1,
                    softWrap = false,
                )

                if (quota.showSlotBadge) {
                    QuotaSlotBadge(
                        isDefaultSlot = quota.isDefaultSlot,
                        slotBadgeText = quota.slotBadgeText,
                    )
                }

                quota.accountLabel?.let { acct ->
                    Text(
                        text = acct,
                        style = typography.meta,
                        color = colors.fgTertiary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                }
            }

            quota.creditsText?.let { credits ->
                Text(
                    text = credits,
                    style = typography.codeMedium,
                    color = colors.fgSecondary,
                    maxLines = 1,
                )
            }
        }

        quota.windowGroups.forEach { group ->
            Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                group.groupHeading?.let { heading ->
                    Text(
                        text = heading,
                        style = typography.metaMedium,
                        color = colors.fgTertiary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }

                group.windows.forEach { win ->
                    val displayLabel = localizedQuotaWindowLabel(win.kind, win.fallbackLabel)
                    val valueColor = when {
                        win.isUnknown -> colors.fgTertiary
                        win.remainingPercent <= 10f -> colors.dangerRemoved
                        win.remainingPercent <= 25f -> colors.warning
                        else -> colors.fgPrimary
                    }
                    val barColor = when {
                        win.isUnknown -> colors.fgTertiary
                        win.remainingPercent <= 10f -> colors.dangerRemoved
                        win.remainingPercent <= 25f -> colors.warning
                        else -> colors.fgSecondary
                    }
                    val resetText = win.resetsAtRfc3339?.let { formatQuotaResetCountdown(it) }?.takeIf { it.isNotBlank() }
                    val paceText = win.paceDurationText?.let {
                        stringResource(R.string.w2_settings_usage_pace, it)
                    }

                    Column(verticalArrangement = Arrangement.spacedBy(5.dp)) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                        ) {
                            Text(
                                text = displayLabel,
                                style = typography.meta,
                                color = colors.fgPrimary,
                                maxLines = 2,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f),
                            )
                            Text(
                                text = if (win.isUnknown) {
                                    "—"
                                } else {
                                    stringResource(R.string.w2_settings_usage_left_pct, win.remainingPercentRounded)
                                },
                                style = typography.codeMedium,
                                color = valueColor,
                                maxLines = 1,
                            )
                        }
                        LinearProgressIndicator(
                            progress = {
                                if (win.isUnknown) 0f else (win.remainingPercent / 100f).coerceIn(0f, 1f)
                            },
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(4.dp)
                                .clip(CircleShape),
                            color = barColor,
                            trackColor = colors.subtleFill,
                            strokeCap = StrokeCap.Round,
                            gapSize = 0.dp,
                            drawStopIndicator = {},
                        )
                        if (resetText != null || paceText != null) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                if (resetText != null) {
                                    Text(
                                        text = resetText,
                                        style = typography.meta,
                                        color = colors.fgTertiary,
                                        maxLines = 1,
                                    )
                                }
                                if (resetText != null && paceText != null) {
                                    Text(
                                        text = "·",
                                        style = typography.meta,
                                        color = colors.fgTertiary,
                                    )
                                }
                                if (paceText != null) {
                                    if (win.paceLikelyExhaust) {
                                        Box(
                                            modifier = Modifier
                                                .size(6.dp)
                                                .clip(CircleShape)
                                                .background(colors.warning),
                                        )
                                    }
                                    Text(
                                        text = paceText,
                                        style = if (win.paceLikelyExhaust) typography.metaMedium else typography.meta,
                                        color = if (win.paceLikelyExhaust) colors.warning else colors.fgTertiary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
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
internal fun ProjectedQuotaErrorBlock(errQuota: MobileQuotaErrorVm) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(OrbitSpacing.lg),
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            OrbitProviderIcon(provider = errQuota.provider, size = 16.dp)
            Text(
                text = errQuota.providerLabel,
                style = typography.subheadSemiBold,
                color = colors.fgPrimary,
                maxLines = 1,
                softWrap = false,
            )
            if (errQuota.showSlotBadge) {
                QuotaSlotBadge(
                    isDefaultSlot = errQuota.isDefaultSlot,
                    slotBadgeText = errQuota.slotBadgeText,
                )
            }
            errQuota.accountLabel?.let { acct ->
                Text(
                    text = acct,
                    style = typography.meta,
                    color = colors.fgTertiary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false),
                )
            }
        }
        Text(
            text = localizedQuotaErrorSummary(errQuota.errorCategory),
            style = typography.meta,
            color = colors.warning,
        )
    }
}

// ---------------------------------------------------------------------------
// Shared Utility Functions
// ---------------------------------------------------------------------------

internal const val ORBIT_SETTINGS_PREFS_NAME = "orbit_android_prefs"
internal const val KEY_DEFAULT_PERMISSION_MODE = "default_permission_mode_v1"
internal const val KEY_DEFAULT_PERMISSION_MODE_UPDATED_AT_MS = "default_permission_mode_updated_at_ms_v1"
internal const val KEY_ACTIVE_TURN_SEND_BEHAVIOR = "active_turn_send_behavior_v1"
internal const val KEY_ENTER_TO_SEND = "enter_to_send_v1"

private val orbitDefaultPermissionModeState = MutableStateFlow<FfiSessionMode?>(null)
private val orbitSendBehaviorSlugState = MutableStateFlow<String?>(null)
private val orbitEnterToSendState = MutableStateFlow<Boolean?>(null)

internal val OrbitDefaultPermissionModeFlow: StateFlow<FfiSessionMode?> =
    orbitDefaultPermissionModeState.asStateFlow()

internal val OrbitSendBehaviorSlugFlow: StateFlow<String?> =
    orbitSendBehaviorSlugState.asStateFlow()

internal val OrbitEnterToSendFlow: StateFlow<Boolean?> =
    orbitEnterToSendState.asStateFlow()

internal fun normalizeSendBehaviorSlug(raw: String?): String = when (raw?.trim()?.lowercase(Locale.ROOT)) {
    "steer" -> "steer"
    else -> "queue"
}

internal fun hasSavedDefaultPermissionMode(context: Context): Boolean =
    context.getSharedPreferences(ORBIT_SETTINGS_PREFS_NAME, Context.MODE_PRIVATE)
        .contains(KEY_DEFAULT_PERMISSION_MODE)

internal fun loadSavedDefaultPermissionMode(context: Context): FfiSessionMode {
    val raw = context.getSharedPreferences(ORBIT_SETTINGS_PREFS_NAME, Context.MODE_PRIVATE)
        .getString(KEY_DEFAULT_PERMISSION_MODE, null)
        ?.trim()
        ?.lowercase(Locale.ROOT)
    return when (raw) {
        "auto" -> FfiSessionMode.Auto
        "accept_edits" -> FfiSessionMode.AcceptEdits
        "full_access" -> FfiSessionMode.FullAccess
        "default" -> FfiSessionMode.Default
        else -> FfiSessionMode.AcceptEdits
    }
}

internal fun loadSavedDefaultPermissionModeUpdatedAtMs(context: Context): Long {
    val prefs = context.getSharedPreferences(ORBIT_SETTINGS_PREFS_NAME, Context.MODE_PRIVATE)
    val stored = prefs.getLong(KEY_DEFAULT_PERMISSION_MODE_UPDATED_AT_MS, 0L)
    if (stored > 0L) {
        return stored
    }
    // One-time migration: users who previously picked a non-default permission mode (e.g. Full Access)
    // before timestamps were persisted need a real LWW timestamp so hosts adopt it on startup.
    if (prefs.contains(KEY_DEFAULT_PERMISSION_MODE) && loadSavedDefaultPermissionMode(context) != FfiSessionMode.AcceptEdits) {
        val nowMs = System.currentTimeMillis()
        prefs.edit().putLong(KEY_DEFAULT_PERMISSION_MODE_UPDATED_AT_MS, nowMs).apply()
        return nowMs
    }
    return 0L
}

internal fun saveDefaultPermissionMode(
    context: Context,
    mode: FfiSessionMode,
    updatedAtMs: Long = System.currentTimeMillis(),
): Long {
    val normalized = OrbitFormatters.normalizeSessionMode(mode)
    val slug = when (normalized) {
        FfiSessionMode.Auto -> "auto"
        FfiSessionMode.AcceptEdits -> "accept_edits"
        FfiSessionMode.FullAccess -> "full_access"
        else -> "default"
    }
    val editor = context.getSharedPreferences(ORBIT_SETTINGS_PREFS_NAME, Context.MODE_PRIVATE)
        .edit()
        .putString(KEY_DEFAULT_PERMISSION_MODE, slug)
    if (updatedAtMs > 0L) {
        editor.putLong(KEY_DEFAULT_PERMISSION_MODE_UPDATED_AT_MS, updatedAtMs)
    }
    editor.apply()
    orbitDefaultPermissionModeState.value = normalized
    return updatedAtMs
}

internal fun loadSavedSendBehaviorSlug(context: Context): String {
    val raw = context.getSharedPreferences(ORBIT_SETTINGS_PREFS_NAME, Context.MODE_PRIVATE)
        .getString(KEY_ACTIVE_TURN_SEND_BEHAVIOR, "queue")
    return normalizeSendBehaviorSlug(raw)
}

internal fun saveSendBehaviorSlug(context: Context, slug: String) {
    val normalized = normalizeSendBehaviorSlug(slug)
    context.getSharedPreferences(ORBIT_SETTINGS_PREFS_NAME, Context.MODE_PRIVATE)
        .edit()
        .putString(KEY_ACTIVE_TURN_SEND_BEHAVIOR, normalized)
        .apply()
    orbitSendBehaviorSlugState.value = normalized
}

internal fun loadSavedEnterToSend(context: Context): Boolean =
    context.getSharedPreferences(ORBIT_SETTINGS_PREFS_NAME, Context.MODE_PRIVATE)
        .getBoolean(KEY_ENTER_TO_SEND, true)

internal fun saveEnterToSend(context: Context, enabled: Boolean) {
    context.getSharedPreferences(ORBIT_SETTINGS_PREFS_NAME, Context.MODE_PRIVATE)
        .edit()
        .putBoolean(KEY_ENTER_TO_SEND, enabled)
        .apply()
    orbitEnterToSendState.value = enabled
}

internal fun hostConnectionDotColor(
    state: FfiConnectionState,
    colors: OrbitColors,
): Color = when (state) {
    FfiConnectionState.ONLINE_DIRECT -> colors.directAdded
    FfiConnectionState.ONLINE_RELAY -> colors.relay
    FfiConnectionState.CONNECTING_DIRECT, FfiConnectionState.CONNECTING_RELAY -> colors.warning
    FfiConnectionState.DISCONNECTED -> colors.dangerRemoved
}

internal fun formatQuotaResetCountdown(rawRfc3339: String): String {
    val trimmed = rawRfc3339.trim()
    val targetInstant = runCatching { Instant.parse(trimmed) }
        .recoverCatching { OffsetDateTime.parse(trimmed).toInstant() }
        .getOrNull() ?: return "Resets $trimmed"

    val remainingMinutes = Duration.between(Instant.now(), targetInstant).toMinutes()
    if (remainingMinutes <= 0L) return "Resets momentarily"

    val days = remainingMinutes / (24L * 60L)
    val hours = (remainingMinutes % (24L * 60L)) / 60L
    val mins = remainingMinutes % 60L
    return when {
        days > 0L && hours > 0L -> "Resets in ${days}d ${hours}h"
        days > 0L -> "Resets in ${days}d"
        hours > 0L && mins > 0L -> "Resets in ${hours}h ${mins}m"
        hours > 0L -> "Resets in ${hours}h"
        else -> "Resets in ${mins}m"
    }
}

internal fun copyToClipboardSensitive(
    context: Context,
    label: String,
    value: String,
    sensitive: Boolean = false,
) {
    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
    val clip = ClipData.newPlainText(label, value)
    if (sensitive && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        clip.description.extras = PersistableBundle().apply {
            putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
        }
    }
    cm.setPrimaryClip(clip)
}

/**
 * Collects workspace/project directories strictly belonging to `hostId` (never inherits another host's cwd).
 */
internal fun collectHostScopedCwds(
    ui: OrbitUiState?,
    hostId: String,
): List<String> {
    if (ui == null || hostId.isBlank()) return emptyList()
    val out = mutableListOf<String>()
    val seen = LinkedHashSet<String>()
    fun addDir(raw: String?) {
        val clean = raw?.trim().orEmpty()
        if (clean.isNotEmpty() && clean != "~" && seen.add(clean)) {
            out.add(clean)
        }
    }
    if (ui.selectedHostId == hostId) {
        addDir(ui.activeCwd)
    }
    ui.projects.filter { it.hostId == hostId }.forEach { proj ->
        proj.directories.forEach { addDir(it) }
    }
    val detail = ui.hostDetail?.takeIf { it.host.hostId == hostId }
    if (detail != null) {
        detail.workspaces.forEach { addDir(it.cwd) }
        detail.discoveredProjects.forEach { addDir(it.path) }
        detail.agents.forEach { addDir(it.cwd) }
    }
    return out
}

internal fun formatTokenCompact(n: ULong): String {
    val value = n.toDouble()
    return when {
        value >= 1_000_000_000.0 -> "%.2fB".format(Locale.US, value / 1_000_000_000.0)
        value >= 1_000_000.0 -> "%.2fM".format(Locale.US, value / 1_000_000.0)
        value >= 1_000.0 -> "%.1fk".format(Locale.US, value / 1_000.0)
        else -> n.toString()
    }
}

internal fun formatUsdAmount(usd: Double): String {
    val neg = usd < 0.0
    val absVal = if (neg) -usd else usd
    val formatted = "%,.2f".format(Locale.US, absVal)
    return if (neg) "-$$formatted" else "$$formatted"
}

internal fun settingsGroupLabelRes(group: SettingsGroupId): Int = when (group) {
    SettingsGroupId.PREFERENCES -> R.string.w2_settings_group_preferences
    SettingsGroupId.FLEET_SYNC -> R.string.w2_settings_group_fleet_sync
    SettingsGroupId.AGENTS_SAFETY -> R.string.w2_settings_group_agents_safety
    SettingsGroupId.CONTEXT_EXTENSIONS -> R.string.w2_settings_group_context_extensions
}

internal fun settingsResTitle(@StringRes resId: Int): Int = resId
