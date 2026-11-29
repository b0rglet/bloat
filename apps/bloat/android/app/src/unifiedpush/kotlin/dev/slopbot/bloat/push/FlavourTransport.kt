package dev.slopbot.bloat.push

import android.app.Activity
import android.app.BroadcastOptions
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID
import java.util.concurrent.Executors

/**
 * UnifiedPush. The person's distributor app (ntfy, for example) keeps the
 * connection; its server is also the Matrix push gateway. A server without a
 * Matrix gateway is reported to Dart, never replaced by a public gateway.
 */
internal object FlavourTransport : PushTransport {
    private const val LINK_REQUEST = 0x5B02
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val linkWaiters = mutableListOf<() -> Unit>()

    /** A distributor link screen is open; later registrations wait for it. */
    private var linking = false

    /**
     * The person left the link screen without choosing. Only their own
     * request opens it again: resuming Bloat, which leaving the screen does,
     * must not reopen it.
     */
    private var linkDeclined = false

    /** The endpoint whose gateway is being looked up. */
    private var discovering: String? = null

    fun state(context: Context): UnifiedPushState {
        val preferences = context.getSharedPreferences("dev.slopbot.bloat.unifiedpush", Context.MODE_PRIVATE)
        return UnifiedPushState(
            object : PushStore {
                override fun get(key: String) = preferences.getString(key, null)

                override fun put(values: Map<String, String?>) {
                    val editor = preferences.edit()
                    values.forEach { (key, value) -> if (value == null) editor.remove(key) else editor.putString(key, value) }
                    editor.commit()
                }
            },
        )
    }

    /** Installed apps that accept registrations, other than Bloat. */
    private fun distributors(context: Context): List<String> =
        context.packageManager.queryBroadcastReceivers(Intent(UnifiedPushProtocol.REGISTER), 0)
            .map { it.activityInfo.packageName }
            .filter { it != context.packageName }
            .distinct()

    override fun registration(
        context: Context,
        activity: Activity?,
        request: Boolean,
        interactive: Boolean,
        reply: (Map<String, Any>) -> Unit,
    ) {
        val state = state(context)
        val installed = distributors(context)
        state.distributor?.let { if (it !in installed) state.forgetDistributor() }
        if (state.distributor == null) {
            val retry = { registration(context, null, false, false, reply) }
            when {
                installed.isEmpty() -> return reply(mapOf("unavailable" to "distributor"))
                installed.size == 1 -> state.useDistributor(installed.single())
                // Each account asks; they all wait for the one link screen.
                linking -> {
                    linkWaiters += retry
                    return
                }
                // Several distributors: the person picks one in the distributor's
                // own link screen, which answers with a PendingIntent it created.
                request && activity != null && (interactive || !linkDeclined) -> {
                    if (!link(activity)) return reply(mapOf("unavailable" to "distributor"))
                    linking = true
                    linkWaiters += retry
                    return
                }
                else -> return reply(mapOf("unavailable" to "distributorChoice"))
            }
        }
        val endpoint = state.endpoint
        if (endpoint == null) {
            register(context, state, request)
        } else if (state.shouldDiscover(request)) {
            discover(context, endpoint)
        }
        reply(state.snapshot())
    }

    private fun link(activity: Activity): Boolean = try {
        activity.startActivityForResult(Intent(Intent.ACTION_VIEW, Uri.parse(UnifiedPushProtocol.LINK_URI)), LINK_REQUEST)
        true
    } catch (_: android.content.ActivityNotFoundException) {
        false
    }

    override fun activityResult(context: Context, requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != LINK_REQUEST) return false
        val linked = if (resultCode == Activity.RESULT_OK) pendingIntent(data)?.creatorPackage else null
        val chosen = linked != null && linked in distributors(context)
        if (chosen) state(context).useDistributor(linked!!)
        linkDeclined = !chosen
        val waiting = linkWaiters.isNotEmpty()
        finishLink()
        // The waiters report the choice. With none (the activity that opened
        // the screen was replaced meanwhile), Dart is told to ask again.
        if (chosen && !waiting) MobilePush.registrationChanged()
        return true
    }

    override fun detached() {
        if (linking) finishLink()
    }

    private fun finishLink() {
        linking = false
        linkWaiters.toList().also { linkWaiters.clear() }.forEach { it() }
    }

    @Suppress("DEPRECATION")
    private fun pendingIntent(data: Intent?): PendingIntent? = when {
        data == null -> null
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU ->
            data.getParcelableExtra(UnifiedPushProtocol.EXTRA_PI, PendingIntent::class.java)
        else -> data.getParcelableExtra(UnifiedPushProtocol.EXTRA_PI)
    }

    private var registering: String? = null

    private fun register(context: Context, state: UnifiedPushState, request: Boolean) {
        val distributor = state.distributor ?: return
        val token = state.registrationToken { UUID.randomUUID().toString() }
        // One REGISTER per token unless Dart asks again (a tap to retry).
        if (registering == token && !request) return
        registering = token
        send(
            context,
            distributor,
            Intent(UnifiedPushProtocol.REGISTER)
                .putExtra(UnifiedPushProtocol.EXTRA_TOKEN, token)
                .putExtra("message", "Bloat")
                // AND_2 distributors identify the app and its features this way.
                .putExtra("application", context.packageName)
                .putExtra("features", arrayOf(UnifiedPushProtocol.FEATURE_BYTES_MESSAGE)),
        )
    }

    override fun unregister(context: Context) {
        val state = state(context)
        val distributor = state.distributor
        val token = state.token
        if (distributor != null && token != null) {
            send(context, distributor, Intent(UnifiedPushProtocol.UNREGISTER).putExtra(UnifiedPushProtocol.EXTRA_TOKEN, token))
        }
        state.unregistered(token, null)
        registering = null
    }

    /** Acknowledges a distributor intent that carried an `id`, as the spec requires. */
    fun acknowledge(context: Context, token: String, id: String) {
        val distributor = state(context).distributor ?: return
        send(
            context,
            distributor,
            Intent(UnifiedPushProtocol.MESSAGE_ACK)
                .putExtra(UnifiedPushProtocol.EXTRA_TOKEN, token)
                .putExtra(UnifiedPushProtocol.EXTRA_ID, id),
        )
    }

    /**
     * Sends to the distributor with Bloat's identity: shared broadcast identity
     * on Android 14 and later, and a PendingIntent Bloat created for older
     * distributors.
     */
    private fun send(context: Context, distributor: String, intent: Intent) {
        intent.setPackage(distributor).putExtra(
            UnifiedPushProtocol.EXTRA_PI,
            PendingIntent.getBroadcast(context, 0, Intent(UnifiedPushProtocol.DUMMY_APP), PendingIntent.FLAG_IMMUTABLE),
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            context.sendBroadcast(intent, null, BroadcastOptions.makeBasic().setShareIdentityEnabled(true).toBundle())
        } else {
            context.sendBroadcast(intent)
        }
    }

    /**
     * Asks the endpoint's server for its Matrix gateway, then tells Dart. One
     * lookup runs at a time. After a failed one, only Dart's retry or the
     * person's request starts another (see [UnifiedPushState.shouldDiscover]),
     * so the change it reports cannot start the next lookup itself.
     */
    fun discover(context: Context, endpoint: String, done: () -> Unit = {}) {
        if (discovering == endpoint) return done()
        discovering = endpoint
        val application = context.applicationContext
        worker.execute {
            val url = GatewayDiscovery.url(endpoint)
            val result = if (url == null) Discovery.None else fetch(url)
            state(application).discovered(endpoint, result)
            main.post {
                if (discovering == endpoint) discovering = null
                MobilePush.registrationChanged()
                done()
            }
        }
    }

    private fun fetch(url: String): Discovery = try {
        val connection = URL(url).openConnection() as HttpURLConnection
        try {
            connection.connectTimeout = 10_000
            connection.readTimeout = 10_000
            connection.instanceFollowRedirects = false
            connection.setRequestProperty("Accept", "application/json")
            val status = connection.responseCode
            val body = if (status == 200) {
                connection.inputStream.use { input ->
                    // At most 4 KiB: the answer is one small JSON object.
                    val buffer = ByteArray(4096)
                    var size = 0
                    while (size < buffer.size) {
                        val count = input.read(buffer, size, buffer.size - size)
                        if (count < 0) break
                        size += count
                    }
                    String(buffer, 0, size, Charsets.UTF_8)
                }
            } else {
                null
            }
            GatewayDiscovery.result(url, status, body)
        } finally {
            connection.disconnect()
        }
    } catch (_: java.io.IOException) {
        Discovery.Failed
    }
}
