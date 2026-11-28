package dev.slopbot.desktop_services

import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class BrowserRouteTest {
    private val callback = assertNotNull(BrowserRoute.callback("dev.slopbot.bloat:/auth/callback"))

    @Test
    fun signInPagesMustBeHttpsOrLoopbackHttp() {
        for (url in listOf(
            "https://matrix.example/oauth2/auth?client_id=a",
            "http://localhost:8008/auth",
            "http://127.0.0.1:8008/auth",
            "http://[::1]:8008/auth",
        )) {
            assertNotNull(BrowserRoute.signInUrl(url), url)
        }
        for (url in listOf(
            "http://matrix.example/auth",
            "http://127.0.0.2/auth",
            "intent://auth#Intent;scheme=https;end",
            "javascript:alert(1)",
            "file:///sdcard/page.html",
            "content://provider/page",
            "https:relative",
            "not a url",
        )) {
            assertNull(BrowserRoute.signInUrl(url), url)
        }
    }

    @Test
    fun onlyTheExactCallbackRouteMatches() {
        assertTrue(BrowserRoute.matches("dev.slopbot.bloat:/auth/callback?code=c&state=s", callback))
        assertTrue(BrowserRoute.matches("DEV.SLOPBOT.BLOAT:/auth/callback?code=c", callback))
        for (returned in listOf(
            "https://example.test/auth/callback?code=c",
            "dev.slopbot.bloat://auth/callback?code=c",
            "dev.slopbot.bloat:/auth/other?code=c",
            "dev.slopbot.bloat:/auth/callback/extra?code=c",
            "dev.slopbot.bloat://user@host/auth/callback",
            "dev.slopbot.bloat://host:1/auth/callback",
            "dev.slopbot.bloat:auth/callback",
            "dev.slopbot.bloat:/auth/call%62ack",
            "not a url",
        )) {
            assertFalse(BrowserRoute.matches(returned, callback), returned)
        }
    }

    @Test
    fun callbacksNeedASchemeAndAPlainRoute() {
        assertNull(BrowserRoute.callback("/auth/callback"))
        assertNull(BrowserRoute.callback("dev.slopbot.bloat:opaque"))
        assertNull(BrowserRoute.callback("dev.slopbot.bloat://user@host/auth"))
        assertNull(BrowserRoute.callback("dev.slopbot.bloat://host:1/auth"))
    }
}
