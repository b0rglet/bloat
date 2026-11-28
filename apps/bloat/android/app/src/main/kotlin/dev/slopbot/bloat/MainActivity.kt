package dev.slopbot.bloat

import android.content.Intent
import dev.slopbot.bloat.push.MobilePush
import dev.slopbot.bloat.push.PushAlerts
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MobilePush.bind(flutterEngine.dartExecutor.binaryMessenger, this)
        // Started by tapping an alert while Bloat was not running.
        MobilePush.opened(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        MobilePush.opened(intent)
    }

    override fun onResume() {
        super.onResume()
        PushAlerts.foreground = true
    }

    override fun onPause() {
        PushAlerts.foreground = false
        super.onPause()
    }

    override fun onDestroy() {
        MobilePush.unbind(this)
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        MobilePush.permissionResult(requestCode)
    }

    @Deprecated("Flutter's plugins still receive results this way.")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        MobilePush.activityResult(requestCode, resultCode, data)
    }
}
