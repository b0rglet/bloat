package dev.slopbot.bloat.push

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Bundle
import dev.slopbot.bloat.MainActivity
import dev.slopbot.bloat.R
import java.security.SecureRandom

/**
 * Posts and withdraws Bloat's alerts. Like the iOS alert, each one says only
 * "New message": pushes carry IDs, not content. Alerts are skipped while Bloat
 * is in the foreground, where the timeline and unread counts already show it.
 */
internal object PushAlerts {
    private const val CHANNEL = "messages"
    private const val ID = 1
    const val ACTION_OPEN = "dev.slopbot.bloat.action.OPEN_PUSH"
    private const val EXTRA_ACCOUNT = "dev.slopbot.bloat.push.account"
    private const val EXTRA_ROOM = "dev.slopbot.bloat.push.room"
    private const val EXTRA_EVENT = "dev.slopbot.bloat.push.event"
    private const val EXTRA_NONCE = "dev.slopbot.bloat.push.nonce"
    private const val PREFERENCES = "dev.slopbot.bloat.push"

    @Volatile
    var foreground = false

    fun handle(context: Context, message: PushMessage) {
        when (message) {
            is PushMessage.Show -> if (!foreground) show(context, message.target)
            is PushMessage.Clear -> clear(context, message.account)
        }
    }

    private fun manager(context: Context) = context.getSystemService(NotificationManager::class.java)

    private fun tag(target: PushTarget) = "${target.account}/${target.event}"

    fun show(context: Context, target: PushTarget) {
        val manager = manager(context)
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL, "Messages", NotificationManager.IMPORTANCE_HIGH),
        )
        val open = Intent(context, MainActivity::class.java)
            .setAction(ACTION_OPEN)
            .putExtra(EXTRA_ACCOUNT, target.account)
            .putExtra(EXTRA_ROOM, target.room)
            .putExtra(EXTRA_EVENT, target.event)
            .putExtra(EXTRA_NONCE, nonce(context))
        val tap = PendingIntent.getActivity(
            context,
            tag(target).hashCode(),
            open,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val alert = Notification.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_bloat)
            .setContentTitle("Bloat")
            .setContentText("New message")
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setAutoCancel(true)
            .setContentIntent(tap)
            .addExtras(
                Bundle().apply {
                    putString(EXTRA_ACCOUNT, target.account)
                    putString(EXTRA_ROOM, target.room)
                    putString(EXTRA_EVENT, target.event)
                },
            )
            .build()
        manager.notify(tag(target), ID, alert)
    }

    /** Delivered alerts of one account, as `id`, `room` and `event`. */
    fun delivered(context: Context, account: String): List<Map<String, String>> =
        manager(context).activeNotifications.mapNotNull { status ->
            val extras = status.notification.extras
            val target = PushMessages.target(
                extras.getString(EXTRA_ACCOUNT),
                extras.getString(EXTRA_ROOM),
                extras.getString(EXTRA_EVENT),
            )
            if (target?.account != account || status.tag != tag(target)) {
                null
            } else {
                mapOf("id" to status.tag, "room" to target.room, "event" to target.event)
            }
        }

    fun clearDelivered(context: Context, account: String, ids: Set<String>) {
        val manager = manager(context)
        delivered(context, account).forEach { alert ->
            val id = alert.getValue("id")
            if (id in ids) manager.cancel(id, ID)
        }
    }

    fun clear(context: Context, account: String) {
        val manager = manager(context)
        delivered(context, account).forEach { manager.cancel(it.getValue("id"), ID) }
    }

    /**
     * The target of a tapped alert. The activity is exported for the launcher,
     * so an intent from another app could carry the same extras; only alerts
     * posted here know this installation's nonce.
     */
    fun opened(context: Context, intent: Intent?): PushTarget? {
        if (intent?.action != ACTION_OPEN || intent.getStringExtra(EXTRA_NONCE) != nonce(context)) return null
        return PushMessages.target(
            intent.getStringExtra(EXTRA_ACCOUNT),
            intent.getStringExtra(EXTRA_ROOM),
            intent.getStringExtra(EXTRA_EVENT),
        )
    }

    @Synchronized
    private fun nonce(context: Context): String {
        val preferences = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
        preferences.getString("nonce", null)?.let { return it }
        val bytes = ByteArray(16).also { SecureRandom().nextBytes(it) }
        val value = bytes.joinToString("") { "%02x".format(it) }
        preferences.edit().putString("nonce", value).apply()
        return value
    }
}
