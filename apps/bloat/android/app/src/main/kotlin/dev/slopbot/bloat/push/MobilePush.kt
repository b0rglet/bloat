package dev.slopbot.bloat.push

import android.Manifest
import android.app.Activity
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * The `dev.slopbot.bloat/mobile_push` channel, with the same methods as the
 * iOS Runner: `registration`, `takeAction`, `delivered`, `clearDelivered`,
 * `clear`, `unregister` and `settings`; it calls `action` and
 * `registrationChanged` back. Push policy stays in Dart.
 */
internal object MobilePush : MethodChannel.MethodCallHandler {
    private const val PERMISSION_REQUEST = 0x5B01
    private const val PREFERENCES = "dev.slopbot.bloat.push"

    private var channel: MethodChannel? = null
    private var context: Context? = null
    private var activity: Activity? = null
    private var pending: PushTarget? = null
    private val permissionPrompt = NotificationPermissionPrompt()

    fun bind(messenger: BinaryMessenger, activity: Activity) {
        channel?.setMethodCallHandler(null)
        this.activity = activity
        context = activity.applicationContext
        channel = MethodChannel(messenger, "dev.slopbot.bloat/mobile_push").also {
            it.setMethodCallHandler(this)
        }
    }

    fun unbind(activity: Activity) {
        if (this.activity !== activity) return
        channel?.setMethodCallHandler(null)
        channel = null
        this.activity = null
        permissionPrompt.cancel()
        FlavourTransport.detached()
    }

    /** A tapped alert, delivered to Dart when it asks with `takeAction`. */
    fun opened(intent: Intent?) {
        val context = context ?: return
        val target = PushAlerts.opened(context, intent) ?: return
        pending = target
        channel?.invokeMethod("action", null)
    }

    /** The transport's token changed or registration failed; Dart asks again. */
    fun registrationChanged() {
        channel?.invokeMethod("registrationChanged", null)
    }

    fun activityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        val context = context ?: return
        FlavourTransport.activityResult(context, requestCode, resultCode, data)
    }

    fun permissionResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != PERMISSION_REQUEST) return
        permissionPrompt.complete(grantResults) {
            context?.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
                ?.edit()?.putBoolean("permissionRequested", true)?.apply()
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val context = context ?: return result.success(null)
        when (call.method) {
            // A bool, as on iOS, or `request` and `interactive` from Android's Dart side.
            "registration" -> {
                val options = call.arguments as? Map<*, *>
                val request = call.arguments == true || options?.get("request") == true
                registration(context, request, options?.get("interactive") == true, result)
            }
            "takeAction" -> {
                result.success(pending?.toMap())
                pending = null
            }
            "delivered" -> {
                val account = call.arguments as? String ?: return result.success(emptyList<Any>())
                result.success(PushAlerts.delivered(context, account))
            }
            "clearDelivered" -> {
                val account = call.argument<Any?>("account") as? String
                val ids = (call.argument<Any?>("ids") as? List<*>)?.filterIsInstance<String>()?.toSet()
                if (account != null && ids != null) PushAlerts.clearDelivered(context, account, ids)
                result.success(null)
            }
            "clear" -> {
                val account = call.arguments as? String
                if (account != null) {
                    if (pending?.account == account) pending = null
                    PushAlerts.clear(context, account)
                }
                result.success(null)
            }
            "unregister" -> {
                // No saved account is left. A withdrawn registration makes the
                // gateway report it gone, so homeservers drop its pushers.
                FlavourTransport.unregister(context)
                result.success(null)
            }
            "settings" -> {
                val opened = runCatching {
                    (activity ?: return@runCatching false).startActivity(
                        Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                            .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName),
                    )
                    true
                }.getOrDefault(false)
                result.success(opened)
            }
            else -> result.notImplemented()
        }
    }

    private fun registration(context: Context, request: Boolean, interactive: Boolean, result: MethodChannel.Result) {
        val preferences = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
        val asked = preferences.getBoolean("permissionRequested", false)
        val granted = Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        val activity = activity
        if (!granted && activity != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val waiting = permissionPrompt.waitForResult(
                canRequest = request && !asked,
                request = {
                    activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), PERMISSION_REQUEST)
                },
                resume = { answered ->
                    if (answered) registration(context, false, interactive, result)
                    else result.success(mapOf("permission" to "undecided"))
                },
            )
            if (waiting) return
        }
        val enabled = granted && context.getSystemService(NotificationManager::class.java).areNotificationsEnabled()
        val permission = when {
            enabled -> "allowed"
            granted || asked -> "denied"
            else -> "undecided"
        }
        if (permission != "allowed") return result.success(mapOf("permission" to permission))
        FlavourTransport.registration(context, activity, request, interactive) { state ->
            result.success(state + ("permission" to permission))
        }
    }
}
