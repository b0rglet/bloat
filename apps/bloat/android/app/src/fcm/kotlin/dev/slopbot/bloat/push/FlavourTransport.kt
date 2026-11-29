package dev.slopbot.bloat.push

import android.app.Activity
import android.content.Context
import android.content.Intent
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import com.google.android.gms.tasks.Task
import com.google.firebase.FirebaseApp
import com.google.firebase.FirebaseOptions
import com.google.firebase.messaging.FirebaseMessaging
import dev.slopbot.bloat.BuildConfig

/**
 * Firebase Cloud Messaging. The Firebase project comes from the build
 * (firebase.properties), not Google's services plugin, and automatic
 * registration is off in the manifest: nothing contacts Firebase until Dart
 * asks for a registration with notifications allowed.
 *
 * Firebase Messaging 25.1 deprecated tokens in favour of installation IDs,
 * but Sygnal sends FCM's `token` field and has no installation ID support, so
 * Bloat keeps registering tokens.
 */
@Suppress("DEPRECATION")
internal object FlavourTransport : PushTransport {
    private val configured =
        BuildConfig.FIREBASE_APPLICATION_ID.isNotEmpty() &&
            BuildConfig.FIREBASE_API_KEY.isNotEmpty() &&
            BuildConfig.FIREBASE_PROJECT_ID.isNotEmpty()

    /** Called from the application so a push that starts the process finds Firebase ready. */
    override fun initialize(context: Context) {
        if (!configured || FirebaseApp.getApps(context).isNotEmpty()) return
        FirebaseApp.initializeApp(
            context,
            FirebaseOptions.Builder()
                .setApplicationId(BuildConfig.FIREBASE_APPLICATION_ID)
                .setApiKey(BuildConfig.FIREBASE_API_KEY)
                .setProjectId(BuildConfig.FIREBASE_PROJECT_ID)
                .build(),
        )
    }

    /** The last unregistration's token deletion, until it completes. */
    private var deleting: Task<Void>? = null

    override fun registration(
        context: Context,
        activity: Activity?,
        request: Boolean,
        interactive: Boolean,
        reply: (Map<String, Any>) -> Unit,
    ) {
        if (!configured) return reply(mapOf("unavailable" to "firebase"))
        val services = GoogleApiAvailability.getInstance().isGooglePlayServicesAvailable(context)
        if (services != ConnectionResult.SUCCESS) return reply(mapOf("unavailable" to "playServices"))
        // Until a deletion completes, Firebase can still return the cached
        // token it is withdrawing, and a pusher registered with it gets nothing.
        deleting?.let { pending ->
            if (!pending.isComplete) {
                pending.addOnCompleteListener { registration(context, activity, request, interactive, reply) }
                return
            }
            deleting = null
        }
        initialize(context)
        val messaging = FirebaseMessaging.getInstance()
        // Lets Firebase refresh the token from now on; onNewToken reports it.
        messaging.isAutoInitEnabled = true
        messaging.token.addOnCompleteListener { task ->
            // A failed or cancelled task throws from getResult, so check first.
            val token = if (task.isSuccessful) task.result else null
            reply(if (token.isNullOrEmpty()) mapOf("failed" to true) else mapOf("token" to token))
        }
    }

    override fun unregister(context: Context) {
        if (!configured || FirebaseApp.getApps(context).isEmpty()) return
        FirebaseMessaging.getInstance().apply {
            isAutoInitEnabled = false
            deleting = deleteToken()
        }
    }

    override fun activityResult(context: Context, requestCode: Int, resultCode: Int, data: Intent?) = false
}
