package dev.orbit.android.notifications

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import dev.orbit.android.MainActivity
import dev.orbit.android.R
import dev.orbit.android.ui.shell.formatCompactHostLabel

/**
 * Android notification channel provisioning and canonical deep-link notification dispatcher.
 *
 * Channels:
 * - [CHANNEL_APPROVALS]: High-priority tool approvals, plan approvals, and agent questions.
 * - [CHANNEL_COMPLETIONS]: Default-priority turn completions, goals, and fired timers.
 * - [CHANNEL_ERRORS]: High-priority agent / connection error alerts.
 */
object OrbitNotificationHelper {
    const val CHANNEL_APPROVALS = "orbit_approvals"
    const val CHANNEL_COMPLETIONS = "orbit_completions"
    const val CHANNEL_ERRORS = "orbit_errors"

    private const val GROUP_APPROVALS = "dev.orbit.android.GROUP_APPROVALS"
    private const val GROUP_COMPLETIONS = "dev.orbit.android.GROUP_COMPLETIONS"
    private const val GROUP_ERRORS = "dev.orbit.android.GROUP_ERRORS"

    private const val SUMMARY_ID_APPROVALS = 10_001
    private const val SUMMARY_ID_COMPLETIONS = 10_002
    private const val SUMMARY_ID_ERRORS = 10_003

    private val channelLock = Any()
    @Volatile
    private var cachedChannelsLocaleTag: String? = null

    fun ensureChannels(context: Context) {
        val appContext = context.applicationContext
        val localeTag = appContext.resources.configuration.locales.toLanguageTags()
        if (cachedChannelsLocaleTag == localeTag) return
        synchronized(channelLock) {
            if (cachedChannelsLocaleTag == localeTag) return
            val manager = appContext.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return

            val approvals = NotificationChannel(
                CHANNEL_APPROVALS,
                "Approvals & Decisions",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Tool permission requests, plan approvals, and agent questions requiring your input."
                enableVibration(true)
            }

            val completions = NotificationChannel(
                CHANNEL_COMPLETIONS,
                "Completed Runs",
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                description = "Notifications when an autonomous agent, goal, or scheduled timer finishes."
            }

            val errors = NotificationChannel(
                CHANNEL_ERRORS,
                "Errors & Alerts",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Agent runtime failures, verify failures, and conflict alerts."
                enableVibration(true)
            }

            manager.createNotificationChannels(listOf(approvals, completions, errors))
            cachedChannelsLocaleTag = localeTag
        }
    }

    fun hasNotificationPermission(context: Context): Boolean {
        val appContext = context.applicationContext
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                appContext,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) return false
        }
        return NotificationManagerCompat.from(appContext).areNotificationsEnabled()
    }

    fun buildOpenThreadUri(
        hostId: String,
        agentId: String?,
        eventKind: OrbitPushEventKind? = null,
    ): Uri = Uri.parse(OrbitPushRouter.buildCanonicalOpenUri(hostId, agentId, eventKind))

    fun buildOpenThreadIntent(
        context: Context,
        hostId: String,
        agentId: String?,
        eventKind: OrbitPushEventKind? = null,
    ): Intent =
        Intent(
            Intent.ACTION_VIEW,
            buildOpenThreadUri(hostId, agentId, eventKind),
            context.applicationContext,
            MainActivity::class.java,
        ).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }

    internal fun channelIdFor(channel: OrbitPushChannelRoute): String = when (channel) {
        OrbitPushChannelRoute.APPROVALS -> CHANNEL_APPROVALS
        OrbitPushChannelRoute.COMPLETIONS -> CHANNEL_COMPLETIONS
        OrbitPushChannelRoute.ERRORS -> CHANNEL_ERRORS
    }

    /**
     * Canonical tag shared across both FCM and live-socket notifications so duplicate reports
     * for the same `(eventKind, hostId, agentId)` coalesce into one alert without hash collisions.
     */
    internal fun canonicalTag(
        eventKind: OrbitPushEventKind,
        hostId: String,
        agentId: String?,
    ): String = "${eventKind.slug}:${hostId.trim()}:${agentId?.trim().orEmpty()}"

    internal fun notificationIdFor(eventKind: OrbitPushEventKind): Int = eventKind.ordinal

    private fun groupKeyFor(channelId: String): String = when (channelId) {
        CHANNEL_APPROVALS -> GROUP_APPROVALS
        CHANNEL_ERRORS -> GROUP_ERRORS
        else -> GROUP_COMPLETIONS
    }

    private fun summaryIdFor(channelId: String): Int = when (channelId) {
        CHANNEL_APPROVALS -> SUMMARY_ID_APPROVALS
        CHANNEL_ERRORS -> SUMMARY_ID_ERRORS
        else -> SUMMARY_ID_COMPLETIONS
    }

    private fun summaryTitleFor(channelId: String): String = when (channelId) {
        CHANNEL_APPROVALS -> "Approvals & Decisions"
        CHANNEL_ERRORS -> "Errors & Alerts"
        else -> "Completed Runs"
    }

    fun dispatchPushRoute(
        context: Context,
        route: OrbitPushRoute,
        hostLabel: String? = null,
    ) {
        val channelId = channelIdFor(route.channel)
        val priority = when (route.channel) {
            OrbitPushChannelRoute.APPROVALS, OrbitPushChannelRoute.ERRORS -> NotificationCompat.PRIORITY_HIGH
            OrbitPushChannelRoute.COMPLETIONS -> NotificationCompat.PRIORITY_DEFAULT
        }
        postNotification(
            context = context,
            channelId = channelId,
            hostId = route.hostId,
            agentId = route.agentId,
            eventKind = route.eventKind,
            title = route.title,
            body = route.body,
            priority = priority,
            hostLabel = hostLabel,
        )
    }

    fun notifyApprovalRequired(
        context: Context,
        hostId: String,
        agentId: String,
        title: String,
        body: String,
        hostLabel: String? = null,
    ) {
        postNotification(
            context = context,
            channelId = CHANNEL_APPROVALS,
            hostId = hostId,
            agentId = agentId,
            eventKind = OrbitPushEventKind.PERMISSION_REQUIRED,
            title = title.ifBlank { "Approval required" },
            body = body.ifBlank { "An agent is waiting for your decision." },
            priority = NotificationCompat.PRIORITY_HIGH,
            hostLabel = hostLabel,
        )
    }

    fun notifyAgentCompleted(
        context: Context,
        hostId: String,
        agentId: String,
        title: String,
        body: String,
        hostLabel: String? = null,
    ) {
        postNotification(
            context = context,
            channelId = CHANNEL_COMPLETIONS,
            hostId = hostId,
            agentId = agentId,
            eventKind = OrbitPushEventKind.TURN_COMPLETED,
            title = title.ifBlank { "Turn completed" },
            body = body.ifBlank { "Agent finished its task." },
            priority = NotificationCompat.PRIORITY_DEFAULT,
            hostLabel = hostLabel,
        )
    }

    fun notifyAgentError(
        context: Context,
        hostId: String,
        agentId: String,
        title: String,
        body: String,
        hostLabel: String? = null,
    ) {
        postNotification(
            context = context,
            channelId = CHANNEL_ERRORS,
            hostId = hostId,
            agentId = agentId,
            eventKind = OrbitPushEventKind.AGENT_ERROR,
            title = title.ifBlank { "Agent error" },
            body = body.ifBlank { "An agent encountered an error." },
            priority = NotificationCompat.PRIORITY_HIGH,
            hostLabel = hostLabel,
        )
    }

    fun cancelNotification(
        context: Context,
        hostId: String,
        agentId: String?,
        eventKind: OrbitPushEventKind,
    ) {
        val appContext = context.applicationContext
        val tag = canonicalTag(eventKind, hostId, agentId)
        NotificationManagerCompat.from(appContext).cancel(tag, notificationIdFor(eventKind))
        pruneEmptyGroupSummaries(appContext)
    }

    fun cancelApprovalNotification(
        context: Context,
        hostId: String,
        agentId: String,
    ) {
        cancelNotification(context, hostId, agentId, OrbitPushEventKind.PERMISSION_REQUIRED)
    }

    fun cancelAgentNotifications(
        context: Context,
        hostId: String,
        agentId: String,
    ) {
        val appContext = context.applicationContext
        val nm = NotificationManagerCompat.from(appContext)
        for (kind in OrbitPushEventKind.entries) {
            nm.cancel(canonicalTag(kind, hostId, agentId), notificationIdFor(kind))
        }
        pruneEmptyGroupSummaries(appContext)
    }

    fun cancelHostNotifications(
        context: Context,
        hostId: String,
    ) {
        val cleanHost = hostId.trim()
        if (cleanHost.isEmpty()) return
        val appContext = context.applicationContext
        val manager = appContext.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return
        val nm = NotificationManagerCompat.from(appContext)
        runCatching {
            for (sbn in manager.activeNotifications) {
                val tag = sbn.tag ?: continue
                if (OrbitPushEventKind.entries.any { tag.startsWith("${it.slug}:$cleanHost:") }) {
                    nm.cancel(tag, sbn.id)
                }
            }
        }
        pruneEmptyGroupSummaries(appContext)
    }

    private fun pruneEmptyGroupSummaries(appContext: Context) {
        val manager = appContext.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return
        val nm = NotificationManagerCompat.from(appContext)
        runCatching {
            val active = manager.activeNotifications
            if (active.isEmpty()) return
            var approvalsChildren = 0
            var completionsChildren = 0
            var errorsChildren = 0
            var hasApprovalsSummary = false
            var hasCompletionsSummary = false
            var hasErrorsSummary = false
            for (sbn in active) {
                val isSummary = (sbn.notification.flags and Notification.FLAG_GROUP_SUMMARY) != 0
                if (isSummary) {
                    when (sbn.id) {
                        SUMMARY_ID_APPROVALS -> hasApprovalsSummary = true
                        SUMMARY_ID_COMPLETIONS -> hasCompletionsSummary = true
                        SUMMARY_ID_ERRORS -> hasErrorsSummary = true
                    }
                } else {
                    when (sbn.notification.group) {
                        GROUP_APPROVALS -> approvalsChildren++
                        GROUP_COMPLETIONS -> completionsChildren++
                        GROUP_ERRORS -> errorsChildren++
                    }
                }
            }
            if (hasApprovalsSummary && approvalsChildren < 2) nm.cancel(SUMMARY_ID_APPROVALS)
            if (hasCompletionsSummary && completionsChildren < 2) nm.cancel(SUMMARY_ID_COMPLETIONS)
            if (hasErrorsSummary && errorsChildren < 2) nm.cancel(SUMMARY_ID_ERRORS)
        }
    }

    private fun postNotification(
        context: Context,
        channelId: String,
        hostId: String,
        agentId: String?,
        eventKind: OrbitPushEventKind,
        title: String,
        body: String,
        priority: Int,
        hostLabel: String?,
    ) {
        val appContext = context.applicationContext
        if (!hasNotificationPermission(appContext)) return
        ensureChannels(appContext)

        val tag = canonicalTag(eventKind, hostId, agentId)
        val notificationId = notificationIdFor(eventKind)
        val groupKey = groupKeyFor(channelId)
        val compactHost = hostLabel
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?.let { formatCompactHostLabel(it, "") }
            ?.takeIf { it.isNotEmpty() }

        val pendingIntent = PendingIntent.getActivity(
            appContext,
            tag.hashCode(),
            buildOpenThreadIntent(appContext, hostId, agentId, eventKind),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val category = when (channelId) {
            CHANNEL_ERRORS -> NotificationCompat.CATEGORY_ERROR
            CHANNEL_APPROVALS -> NotificationCompat.CATEGORY_REMINDER
            else -> NotificationCompat.CATEGORY_STATUS
        }

        val notification = NotificationCompat.Builder(appContext, channelId)
            .setSmallIcon(R.drawable.ic_orbit_notification)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(priority)
            .setCategory(category)
            .setGroup(groupKey)
            .setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_CHILDREN)
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)
            .apply {
                if (compactHost != null) {
                    setSubText(compactHost)
                }
            }
            .build()

        val nm = NotificationManagerCompat.from(appContext)
        try {
            nm.notify(tag, notificationId, notification)
            val manager = appContext.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            val otherChildCount = manager?.let { mgr ->
                runCatching {
                    mgr.activeNotifications.count { sbn ->
                        sbn.notification.group == groupKey &&
                            (sbn.notification.flags and Notification.FLAG_GROUP_SUMMARY) == 0 &&
                            (sbn.tag != tag || sbn.id != notificationId)
                    }
                }.getOrDefault(0)
            } ?: 0
            if (otherChildCount >= 1) {
                val summary = NotificationCompat.Builder(appContext, channelId)
                    .setSmallIcon(R.drawable.ic_orbit_notification)
                    .setContentTitle(summaryTitleFor(channelId))
                    .setGroup(groupKey)
                    .setGroupSummary(true)
                    .setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_CHILDREN)
                    .setAutoCancel(true)
                    .build()
                nm.notify(summaryIdFor(channelId), summary)
            }
        } catch (_: SecurityException) {
            // Notification permission can be revoked between the check and delivery.
        }
    }
}
