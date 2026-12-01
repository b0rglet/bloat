package dev.slopbot.bloat.push

import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Binder
import android.os.IBinder

/**
 * Intents from the distributor. Only the current registration's token is
 * accepted; Matrix pushes arrive as the homeserver's unencrypted JSON.
 */
class UnifiedPushReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val state = FlavourTransport.state(context)
        val token = intent.getStringExtra(UnifiedPushProtocol.EXTRA_TOKEN)
        if (!state.owns(token)) return
        intent.getStringExtra(UnifiedPushProtocol.EXTRA_ID)?.let { FlavourTransport.acknowledge(context, token!!, it) }
        when (intent.action) {
            UnifiedPushProtocol.NEW_ENDPOINT -> {
                val endpoint = intent.getStringExtra(UnifiedPushProtocol.EXTRA_ENDPOINT)
                val before = state.snapshot()
                if (!state.newEndpoint(token, endpoint)) return
                if (state.needsDiscovery) {
                    val pending = goAsync()
                    FlavourTransport.discover(context, endpoint!!) { pending.finish() }
                } else if (state.snapshot() != before) {
                    // A too-long endpoint, or a cleared failure.
                    MobilePush.registrationChanged()
                }
            }
            UnifiedPushProtocol.MESSAGE -> {
                val body = intent.getByteArrayExtra(UnifiedPushProtocol.EXTRA_BYTES) ?: return
                PushMessages.fromGatewayBody(body)?.let { PushAlerts.handle(context, it) }
            }
            UnifiedPushProtocol.REGISTRATION_FAILED ->
                if (state.registrationFailed(token)) MobilePush.registrationChanged()
            UnifiedPushProtocol.TEMP_UNAVAILABLE ->
                if (state.temporarilyUnavailable(token)) MobilePush.registrationChanged()
            UnifiedPushProtocol.UNREGISTERED -> {
                val next = UnifiedPushProtocol.EXTRA_NEXT_DISTRIBUTOR.firstNotNullOfOrNull(intent::getStringExtra)
                if (state.unregistered(token, next)) MobilePush.registrationChanged()
            }
        }
    }
}

/**
 * A distributor may bind here for a few seconds to raise Bloat's process
 * priority while it delivers a push, as the spec asks apps to allow.
 */
class RaiseToForegroundService : Service() {
    override fun onBind(intent: Intent?): IBinder = Binder()
}
