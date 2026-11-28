package dev.slopbot.bloat.push

import org.json.JSONException
import org.json.JSONObject

/** The account, room and event a notification opens, as on iOS. */
internal data class PushTarget(val account: String, val room: String, val event: String) {
    fun toMap() = mapOf("account" to account, "room" to room, "event" to event)
}

/** What a push asks the app to do. */
internal sealed interface PushMessage {
    /** A new event: show the generic alert unless Bloat is in the foreground. */
    data class Show(val target: PushTarget) : PushMessage

    /** Nothing is unread for the account any more, for instance after reading elsewhere. */
    data class Clear(val account: String) : PushMessage
}

/**
 * Reads event-ID-only Matrix pushes. The homeserver copies the pusher's
 * `default_payload` into each notification, and Bloat puts the local account
 * scope there, so a push names the account it is for without naming the user.
 */
internal object PushMessages {
    fun account(value: String?): String? =
        value?.takeIf { it.length == 32 && it.all { c -> c in '0'..'9' || c in 'a'..'f' } }

    fun target(account: String?, room: String?, event: String?): PushTarget? {
        val owner = account(account) ?: return null
        if (room == null || !room.startsWith("!") || room.toByteArray().size > 255) return null
        if (event == null || !event.startsWith("$") || event.toByteArray().size > 255) return null
        return PushTarget(owner, room, event)
    }

    private fun message(account: String?, room: String?, event: String?, unread: Int?): PushMessage? {
        target(account, room, event)?.let { return PushMessage.Show(it) }
        // A notification without an event only updates counts.
        if (event.isNullOrEmpty() && unread == 0) return account(account)?.let { PushMessage.Clear(it) }
        return null
    }

    /**
     * The JSON body a homeserver posts to its push gateway, which a UnifiedPush
     * Matrix gateway forwards unchanged. Only the first device's data applies.
     */
    fun fromGatewayBody(body: ByteArray): PushMessage? = try {
        val notification = JSONObject(String(body, Charsets.UTF_8)).getJSONObject("notification")
        val account = notification.optJSONArray("devices")
            ?.optJSONObject(0)
            ?.optJSONObject("data")
            ?.optJSONObject("default_payload")
            ?.optString("bloat_account")
        val unread = notification.optJSONObject("counts")
            ?.takeIf { it.has("unread") }
            ?.optInt("unread", -1)
        message(account, notification.optString("room_id"), notification.optString("event_id"), unread)
    } catch (_: JSONException) {
        null
    }

    /** The flat string map Sygnal sends as an FCM data message. */
    fun fromData(data: Map<String, String>): PushMessage? =
        message(data["bloat_account"], data["room_id"], data["event_id"], data["unread"]?.toIntOrNull())
}
