package dev.slopbot.bloat_matrix

import android.content.Context
import io.flutter.embedding.engine.plugins.FlutterPlugin

/**
 * Prepares the Rust Matrix library for Android before Dart uses it.
 *
 * Flutter attaches plugins before the application's Dart code runs. The Rust
 * TLS verifier asks Android's trust store about certificates through the JVM,
 * so it needs the Java VM and the application context first. Dart loads the
 * same library file through FFI; Android's linker reuses this instance.
 */
class BloatMatrixPlugin : FlutterPlugin {
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        // Throws if the verifier cannot be set up: without it every
        // certificate check would fail, so startup stops instead.
        initTls(binding.applicationContext)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {}

    private companion object {
        init {
            System.loadLibrary("bloat_core")
        }

        /** Implemented in Rust: packages/bloat_matrix/rust/src/android.rs. */
        @JvmStatic
        external fun initTls(context: Context)
    }
}
