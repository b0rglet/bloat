package dev.slopbot.bloat.push

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class UnifiedPushStateTest {
    private class Memory : PushStore {
        val values = mutableMapOf<String, String>()

        override fun get(key: String) = values[key]

        override fun put(values: Map<String, String?>) {
            values.forEach { (key, value) -> if (value == null) this.values.remove(key) else this.values[key] = value }
        }
    }

    private val store = Memory()
    private val state = UnifiedPushState(store)
    private var counter = 0
    private fun token() = state.registrationToken { "token-${++counter}" }

    @Test
    fun onlyTheCurrentTokenIsAccepted() {
        state.useDistributor("io.heckel.ntfy")
        val token = token()
        assertEquals(token, token())
        assertFalse(state.newEndpoint("forged", "https://push.example/up/a"))
        assertFalse(state.newEndpoint(null, "https://push.example/up/a"))
        assertFalse(state.newEndpoint(token, "https://push.example/" + "x".repeat(1000)))
        assertTrue(state.newEndpoint(token, "https://push.example/up/a"))
        assertTrue(state.needsDiscovery)
        assertEquals(mapOf<String, Any>("token" to "https://push.example/up/a"), state.snapshot())
        state.discovered("https://push.example/up/a", Discovery.Gateway("https://push.example/_matrix/push/v1/notify"))
        assertFalse(state.needsDiscovery)
        assertEquals(
            mapOf<String, Any>(
                "token" to "https://push.example/up/a",
                "gateway" to "https://push.example/_matrix/push/v1/notify",
            ),
            state.snapshot(),
        )
    }

    @Test
    fun aServerWithoutAGatewayIsRememberedAndFailuresAreRetried() {
        state.useDistributor("io.heckel.ntfy")
        val token = token()
        state.newEndpoint(token, "https://push.example/up/a")
        state.discovered("https://push.example/up/a", Discovery.Failed)
        assertTrue(state.needsDiscovery)
        assertEquals(true, state.snapshot()["failed"])
        // A result for an endpoint that has since changed is ignored.
        state.discovered("https://push.example/up/old", Discovery.Gateway("https://elsewhere/_matrix/push/v1/notify"))
        assertTrue(state.needsDiscovery)
        state.discovered("https://push.example/up/a", Discovery.None)
        assertFalse(state.needsDiscovery)
        assertEquals(mapOf<String, Any>("token" to "https://push.example/up/a"), state.snapshot())
    }

    @Test
    fun failedRegistrationsGetANewTokenUnlessAlreadyRegistered() {
        state.useDistributor("io.heckel.ntfy")
        val first = token()
        assertFalse(state.registrationFailed("forged"))
        assertTrue(state.registrationFailed(first))
        assertEquals(true, state.snapshot()["failed"])
        val second = token()
        assertTrue(second != first)
        assertTrue(state.newEndpoint(second, "https://push.example/up/b"))
        // The spec ignores a failure after the endpoint arrived.
        assertFalse(state.registrationFailed(second))
        assertEquals("https://push.example/up/b", state.endpoint)
    }

    @Test
    fun unregistrationAndDistributorChangesDropTheRegistration() {
        state.useDistributor("io.heckel.ntfy")
        val token = token()
        state.newEndpoint(token, "https://push.example/up/a")
        assertTrue(state.unregistered(token, "org.unifiedpush.distributor.nextpush"))
        assertEquals("org.unifiedpush.distributor.nextpush", state.distributor)
        assertNull(state.endpoint)
        assertNull(state.token)
        val next = token()
        state.newEndpoint(next, "https://cloud.example/up/b")
        state.useDistributor("io.heckel.ntfy")
        assertNull(state.endpoint)
        assertFalse(state.owns(next))
        assertEquals(emptyMap(), state.snapshot())
    }

    @Test
    fun gatewaysAreFoundOnTheEndpointsOwnServer() {
        assertEquals(
            "https://ntfy.example:8443/_matrix/push/v1/notify",
            GatewayDiscovery.url("https://ntfy.example:8443/upAbC?up=1"),
        )
        assertEquals(
            "http://127.0.0.1:9000/_matrix/push/v1/notify",
            GatewayDiscovery.url("http://127.0.0.1:9000/up/token"),
        )
        assertEquals("http://[::1]/_matrix/push/v1/notify", GatewayDiscovery.url("http://[::1]/up"))
        for (bad in listOf(
            "http://ntfy.example/up",
            "https://user@ntfy.example/up",
            "ftp://ntfy.example/up",
            "/up/relative",
            "not a url",
        )) {
            assertNull(GatewayDiscovery.url(bad), bad)
        }
    }

    @Test
    fun onlyAMatrixGatewayAnswerCounts() {
        val url = "https://ntfy.example/_matrix/push/v1/notify"
        assertEquals(Discovery.Gateway(url), GatewayDiscovery.result(url, 200, """{"unifiedpush":{"gateway":"matrix"}}"""))
        assertEquals(Discovery.None, GatewayDiscovery.result(url, 200, """{"unifiedpush":{"gateway":"other"}}"""))
        assertEquals(Discovery.None, GatewayDiscovery.result(url, 200, "<html>"))
        assertEquals(Discovery.None, GatewayDiscovery.result(url, 404, null))
        assertEquals(Discovery.None, GatewayDiscovery.result(url, 405, null))
        assertEquals(Discovery.Failed, GatewayDiscovery.result(url, 500, null))
        assertEquals(Discovery.Failed, GatewayDiscovery.result(url, 302, null))
    }
}
