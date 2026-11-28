package dev.slopbot.desktop_services

import android.annotation.SuppressLint
import android.app.Activity
import android.app.Application
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.ext.SdkExtensions
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import java.io.FileInputStream
import java.net.URI
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * Android services: protected storage, browser sign-in and file selection.
 * Every other method is not implemented, which Dart reports as unsupported.
 */
class DesktopServicesPlugin :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler,
    PluginRegistry.NewIntentListener,
    PluginRegistry.ActivityResultListener,
    Application.ActivityLifecycleCallbacks {
    private var channel: MethodChannel? = null
    private var context: Context? = null
    private var store: ProtectedStore? = null

    // Keystore and preference commits can block, and store calls must stay
    // ordered, so they run one at a time off the main thread. File reads get
    // their own thread so a large attachment never delays a credential.
    private var storage: ExecutorService? = null
    private var files: ExecutorService? = null
    private val selections = PickedFiles() // Used only on `files`.
    private val main = Handler(Looper.getMainLooper())

    private var activityBinding: ActivityPluginBinding? = null
    private val activity: Activity? get() = activityBinding?.activity

    private class BrowserAttempt(val callback: URI, val reply: MethodChannel.Result) {
        var left = false
    }

    private var browser: BrowserAttempt? = null
    private var selection: MethodChannel.Result? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val context = binding.applicationContext
        this.context = context
        store = ProtectedStore.open(context)
        storage = Executors.newSingleThreadExecutor()
        files = Executors.newSingleThreadExecutor().also {
            // Copies left by a process that ended with selections open.
            it.execute { snapshots(context).deleteRecursively() }
        }
        channel = MethodChannel(binding.binaryMessenger, "dev.slopbot.desktop_services/methods").also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        storage?.shutdown()
        storage = null
        files?.let {
            it.execute { selections.close() }
            it.shutdown()
        }
        files = null
        store = null
        context = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addOnNewIntentListener(this)
        binding.addActivityResultListener(this)
        binding.activity.application.registerActivityLifecycleCallbacks(this)
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivityForConfigChanges() = detachActivity()

    override fun onDetachedFromActivity() {
        detachActivity()
        // Neither the browser nor a picker can report back without the activity.
        takeBrowser()?.error("cancelled", "Browser sign-in was cancelled.", null)
        selection?.success(emptyList<Any>())
        selection = null
    }

    private fun detachActivity() {
        activityBinding?.let {
            it.removeOnNewIntentListener(this)
            it.removeActivityResultListener(this)
            it.activity.application.unregisterActivityLifecycleCallbacks(this)
        }
        activityBinding = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "storage.read", "storage.write", "storage.delete" -> storage(call, result)
            // As on iOS, file intake is the pickers only: no dialogs, clipboard or drops.
            "capabilities" -> result.success(mapOf("authentication" to true))
            "authentication.start" -> startBrowser(call, result)
            "authentication.cancel" -> {
                takeBrowser()?.error("cancelled", "Browser sign-in was cancelled.", null)
                result.success(null)
            }
            "files.pick" -> pick(photos = false, result)
            "files.pickPhotos" -> pick(photos = true, result)
            "files.read" -> read(call, result)
            "files.closeRead" -> closeRead(call, result)
            else -> result.notImplemented()
        }
    }

    private fun storage(call: MethodCall, result: MethodChannel.Result) {
        val store = store
        val storage = storage
        val key = call.argument<Any?>("key")
        val value = call.argument<Any?>("value")
        if (store == null || storage == null) {
            result.notImplemented()
            return
        }
        if (key !is String || call.hasArgument("scope")) {
            result.error("invalidInput", "Android protected storage takes one unscoped string key.", null)
            return
        }
        storage.execute {
            val outcome: Result<Any?> = runCatching {
                when (call.method) {
                    "storage.read" -> store.read(key)
                    "storage.write" -> {
                        if (value !is String) throw StoreFailure("invalidInput", "The protected value must be a string.")
                        store.write(key, value)
                        null
                    }
                    else -> store.delete(key).let { null }
                }
            }
            main.post {
                outcome.fold(
                    onSuccess = { result.success(it) },
                    onFailure = { error ->
                        if (error is StoreFailure) {
                            result.error(error.code, error.message, null)
                        } else {
                            result.error("failed", "The protected store failed.", null)
                        }
                    },
                )
            }
        }
    }

    // Browser sign-in opens a Custom Tab in this task. The Custom Tabs protocol
    // needs only a session extra, which a null binder satisfies; a browser
    // without Custom Tabs opens the page normally. The callback comes back as
    // a VIEW intent to the app's single-task activity, which also closes the
    // tab. Returning to the activity without it means the browser was closed.
    private fun startBrowser(call: MethodCall, result: MethodChannel.Result) {
        val activity = activity
        if (browser != null || activity == null) {
            result.error("busy", "Browser sign-in is already open or unavailable.", null)
            return
        }
        if (call.argument<Any?>("ephemeral") == true) {
            result.error(
                "unsupported",
                "Android browsers do not offer apps a private sign-in session.",
                null,
            )
            return
        }
        val url = (call.argument<Any?>("url") as? String)?.takeIf { BrowserRoute.signInUrl(it) != null }
        val callback = (call.argument<Any?>("callback") as? String)?.let(BrowserRoute::callback)
        if (url == null || callback == null) {
            result.error("invalidInput", "Invalid sign-in address.", null)
            return
        }
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
            .addCategory(Intent.CATEGORY_BROWSABLE)
            .putExtras(Bundle().apply { putBinder(CUSTOM_TABS_SESSION, null) })
        browser = BrowserAttempt(callback, result)
        try {
            activity.startActivity(intent)
        } catch (_: ActivityNotFoundException) {
            takeBrowser()?.error("failed", "No browser is available for sign-in.", null)
        }
    }

    private fun takeBrowser(): MethodChannel.Result? {
        val reply = browser?.reply
        browser = null
        return reply
    }

    override fun onNewIntent(intent: Intent): Boolean {
        val attempt = browser ?: return false
        val returned = intent.dataString ?: return false
        if (intent.action != Intent.ACTION_VIEW || !BrowserRoute.matches(returned, attempt.callback)) {
            return false
        }
        browser = null
        attempt.reply.success(returned)
        return true
    }

    override fun onActivityPaused(activity: Activity) {
        if (activity === this.activity) browser?.left = true
    }

    override fun onActivityResumed(activity: Activity) {
        val attempt = browser
        if (activity !== this.activity || attempt == null || !attempt.left) return
        // The callback arrives through onNewIntent before onResume.
        main.post {
            if (browser === attempt) {
                browser = null
                attempt.reply.error("cancelled", "Browser sign-in was cancelled.", null)
            }
        }
    }

    override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {}
    override fun onActivityStarted(activity: Activity) {}
    override fun onActivityStopped(activity: Activity) {}
    override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) {}
    override fun onActivityDestroyed(activity: Activity) {}

    private fun pick(photos: Boolean, result: MethodChannel.Result) {
        val activity = activity
        if (selection != null || activity == null) {
            result.error("busy", "The file picker is unavailable.", null)
            return
        }
        selection = result
        try {
            activity.startActivityForResult(if (photos) photoPicker() else documentPicker(), PICK_REQUEST)
        } catch (_: ActivityNotFoundException) {
            selection = null
            result.error("failed", "No file picker is available.", null)
        }
    }

    private fun documentPicker(vararg types: String) = Intent(Intent.ACTION_OPEN_DOCUMENT)
        .addCategory(Intent.CATEGORY_OPENABLE)
        .setType("*/*")
        .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        .apply { if (types.isNotEmpty()) putExtra(Intent.EXTRA_MIME_TYPES, types) }

    // The system photo picker is part of Android 13 and reaches Android 11 and
    // 12 through system updates (SDK extension 2). Android 10 gets the
    // document picker limited to photos and videos.
    @SuppressLint("NewApi")
    private fun photoPicker(): Intent {
        val available = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU ||
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
            SdkExtensions.getExtensionVersion(Build.VERSION_CODES.R) >= 2
        if (!available) return documentPicker("image/*", "video/*")
        return Intent(MediaStore.ACTION_PICK_IMAGES).putExtra(
            MediaStore.EXTRA_PICK_IMAGES_MAX,
            minOf(PickedFiles.MAX_COUNT, MediaStore.getPickImagesMaxLimit()),
        )
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != PICK_REQUEST) return false
        val reply = selection ?: return true
        selection = null
        if (resultCode != Activity.RESULT_OK || data == null) {
            reply.success(emptyList<Any>())
            return true
        }
        val clip = data.clipData
        val uris = if (clip != null) {
            (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
        } else {
            listOfNotNull(data.data)
        }
        if (uris.size > PickedFiles.MAX_COUNT) {
            reply.error("invalidInput", "Choose up to four files.", null)
            return true
        }
        val context = context
        val files = files
        if (context == null || files == null) {
            reply.error("failed", "Could not open the selected file.", null)
            return true
        }
        files.execute {
            val opened = mutableListOf<PickedFile>()
            val outcome = runCatching {
                uris.forEach { opened += open(context, it) }
                opened.map { file ->
                    mapOf("id" to selections.add(file), "size" to file.size, "name" to file.name, "mime" to file.mime)
                }
            }
            if (outcome.isFailure) opened.forEach { runCatching { it.close() } }
            main.post {
                outcome.fold(
                    onSuccess = { reply.success(it) },
                    onFailure = { error ->
                        val failure = error as? FileFailure
                        reply.error(failure?.code ?: "failed", failure?.message ?: "Could not open the selected file.", null)
                    },
                )
            }
        }
        return true
    }

    private fun open(context: Context, uri: Uri): PickedFile {
        val resolver = context.contentResolver
        var display: String? = null
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst() && !it.isNull(0)) display = it.getString(0)
        }
        val types = MimeTypeMap.getSingleton()
        val mime = resolver.getType(uri)
            ?: display?.substringAfterLast('.', "")?.lowercase()?.let(types::getMimeTypeFromExtension)
            ?: "application/octet-stream"
        val name = selectedName(display, types.getExtensionFromMimeType(mime))
        val descriptor = resolver.openFileDescriptor(uri, "r")
            ?: throw FileFailure("failed", "Could not open the selected file.")
        val size = descriptor.statSize
        if (size > 0) {
            val input = FileInputStream(descriptor.fileDescriptor)
            return PickedFile(name, mime, size, input.channel) {
                input.close()
                descriptor.close()
            }
        }
        // A pipe has no size and cannot seek: keep a private copy instead.
        return ParcelFileDescriptor.AutoCloseInputStream(descriptor).use {
            PickedFile.snapshot(name, mime, it, snapshots(context))
        }
    }

    private fun snapshots(context: Context) = File(context.cacheDir, "desktop_services/selected")

    private fun read(call: MethodCall, result: MethodChannel.Result) {
        val files = files
        val id = call.argument<Any?>("id")
        val offset = (call.argument<Any?>("offset") as? Number)?.toLong()
        val length = (call.argument<Any?>("length") as? Number)?.toLong()
        if (files == null || id !is String || offset == null || length == null ||
            length !in 1..PickedFiles.MAX_READ.toLong()
        ) {
            result.error("failed", "Could not read the selected file.", null)
            return
        }
        files.execute {
            val outcome = runCatching { selections.read(id, offset, length.toInt()) }
            main.post {
                outcome.fold(
                    onSuccess = { result.success(it) },
                    onFailure = { result.error("failed", "Could not read the selected file.", null) },
                )
            }
        }
    }

    private fun closeRead(call: MethodCall, result: MethodChannel.Result) {
        val files = files
        val id = call.argument<Any?>("id")
        if (files == null) {
            result.success(null)
            return
        }
        files.execute {
            if (id is String) selections.close(id)
            main.post { result.success(null) }
        }
    }

    private companion object {
        const val CUSTOM_TABS_SESSION = "android.support.customtabs.extra.SESSION"
        const val PICK_REQUEST = 0x5D51
    }
}
