package dev.slopbot.bloat.push

import android.os.Handler
import android.os.Looper
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage

/**
 * Receives Sygnal's FCM data messages: the pusher's `default_payload` keys
 * (`bloat_account`) plus `event_id`, `room_id`, `prio` and `unread`, all as
 * strings. Every push for a new event shows an alert, as FCM expects of
 * high-priority messages.
 */
class BloatMessagingService : FirebaseMessagingService() {
    override fun onMessageReceived(message: RemoteMessage) {
        PushMessages.fromData(message.data)?.let { PushAlerts.handle(this, it) }
    }

    // Deprecated with tokens; see FlavourTransport for why Bloat keeps them.
    @Suppress("OVERRIDE_DEPRECATION")
    override fun onNewToken(token: String) {
        Handler(Looper.getMainLooper()).post { MobilePush.registrationChanged() }
    }
}
