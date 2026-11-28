package dev.slopbot.desktop_services

import java.net.URI
import java.net.URISyntaxException

/**
 * Checks for browser sign-in that need no Android classes, so they run in JVM
 * tests. They mirror the iOS plugin: the sign-in page must be HTTPS or HTTP on
 * a loopback address, and only a URI on the caller's exact callback route ends
 * the attempt. The query (code and state) is left to the caller to verify.
 */
internal object BrowserRoute {
    private val loopback = setOf("localhost", "127.0.0.1", "[::1]", "::1")

    fun signInUrl(raw: String): URI? {
        val url = parse(raw) ?: return null
        val host = url.host ?: return null
        return when (url.scheme) {
            "https" -> url
            "http" -> url.takeIf { host in loopback }
            else -> null
        }
    }

    /** The registered callback, which needs a scheme and nothing that a route match ignores. */
    fun callback(raw: String): URI? {
        val callback = parse(raw) ?: return null
        if (callback.scheme.isNullOrEmpty() || callback.isOpaque ||
            callback.rawUserInfo != null || callback.port != -1
        ) {
            return null
        }
        return callback
    }

    fun matches(returned: String, callback: URI): Boolean {
        val route = parse(returned) ?: return false
        return !route.isOpaque &&
            route.scheme.equals(callback.scheme, ignoreCase = true) &&
            route.host == callback.host &&
            route.rawPath == callback.rawPath &&
            route.rawUserInfo == null &&
            route.port == -1
    }

    private fun parse(raw: String): URI? = try {
        URI(raw)
    } catch (_: URISyntaxException) {
        null
    }
}
