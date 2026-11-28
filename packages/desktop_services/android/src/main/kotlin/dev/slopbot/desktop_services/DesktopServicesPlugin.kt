package dev.slopbot.desktop_services

import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * Android services. Only protected storage is implemented; every other method
 * is not implemented, which Dart reports as unsupported.
 */
class DesktopServicesPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var store: ProtectedStore? = null

    // Keystore and preference commits can block, and store calls must stay
    // ordered, so they run one at a time off the main thread.
    private var worker: ExecutorService? = null
    private val main = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        store = ProtectedStore.open(binding.applicationContext)
        worker = Executors.newSingleThreadExecutor()
        channel = MethodChannel(binding.binaryMessenger, "dev.slopbot.desktop_services/methods").also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        worker?.shutdown()
        worker = null
        store = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val store = store
        val worker = worker
        if (store == null || worker == null || !call.method.startsWith("storage.")) {
            result.notImplemented()
            return
        }
        val key = call.argument<Any?>("key")
        val value = call.argument<Any?>("value")
        if (key !is String || call.hasArgument("scope")) {
            result.error("invalidInput", "Android protected storage takes one unscoped string key.", null)
            return
        }
        worker.execute {
            val outcome: Result<Any?> = runCatching {
                when (call.method) {
                    "storage.read" -> store.read(key)
                    "storage.write" -> {
                        if (value !is String) throw StoreFailure("invalidInput", "The protected value must be a string.")
                        store.write(key, value)
                        null
                    }
                    "storage.delete" -> store.delete(key).let { null }
                    else -> throw UnsupportedOperationException()
                }
            }
            main.post {
                outcome.fold(
                    onSuccess = { result.success(it) },
                    onFailure = { error ->
                        when (error) {
                            is StoreFailure -> result.error(error.code, error.message, null)
                            is UnsupportedOperationException -> result.notImplemented()
                            else -> result.error("failed", "The protected store failed.", null)
                        }
                    },
                )
            }
        }
    }
}
