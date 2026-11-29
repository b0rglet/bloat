package dev.slopbot.bloat.push

import android.app.Activity
import android.content.Context
import android.content.Intent

/**
 * How this build receives pushes. Each flavour provides `FlavourTransport`:
 * Firebase Cloud Messaging in `fcm`, UnifiedPush in `unifiedpush`.
 */
internal interface PushTransport {
    /** Prepares the transport when the process starts, before any push arrives. */
    fun initialize(context: Context) {}

    /**
     * Registers if needed and reports the current state: `token` (the push
     * key), for UnifiedPush the `gateway` its server reported or `noGateway`
     * when it has none, `failed` after an error worth retrying, or
     * `unavailable` naming what is missing (`firebase`, `playServices`,
     * `distributor`, `distributorChoice` or `endpoint`). [interactive] is true
     * when the person asked, for example with a tap, rather than the app
     * resuming.
     */
    fun registration(
        context: Context,
        activity: Activity?,
        request: Boolean,
        interactive: Boolean,
        reply: (Map<String, Any>) -> Unit,
    )

    /** Withdraws this device's registration once no saved account is left. */
    fun unregister(context: Context)

    /** A result for an activity this transport started; true when it was its own. */
    fun activityResult(context: Context, requestCode: Int, resultCode: Int, data: Intent?): Boolean

    /** The activity is gone, so a result for an activity started from it may never arrive. */
    fun detached() {}
}
