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
        assertEquals(
            mapOf<String, Any>("token" to "https://push.example/up/a", "noGateway" to true),
            state.snapshot(),
        )
    }

    @Test
    fun afterAFailedLookupOnlyARequestLooksAgain() {
        state.useDistributor("io.heckel.ntfy")
        val token = token()
        assertFalse(state.shouldDiscover(request = true))
        state.newEndpoint(token, "https://push.example/up/a")
        assertTrue(state.shouldDiscover(request = false))
        state.discovered("https://push.example/up/a", Discovery.Failed)
        // The change reported after a failure refreshes without a request.
        assertFalse(state.shouldDiscover(request = false))
        assertTrue(state.shouldDiscover(request = true))
        // A new endpoint is looked up straight away.
        state.newEndpoint(token, "https://push.example/up/b")
        assertTrue(state.shouldDiscover(request = false))
        state.discovered("https://push.example/up/b", Discovery.Gateway("https://push.example/_matrix/push/v1/notify"))
        assertFalse(state.shouldDiscover(request = true))
    }

    @Test
    fun anEndpointTooLongForMatrixIsReportedInsteadOfUsed() {
        state.useDistributor("io.heckel.ntfy")
        val token = token()
        state.newEndpoint(token, "https://push.example/up/a")
        val base = "https://push.example/up/"
        val longest = base + "x".repeat(UnifiedPushState.MAX_ENDPOINT_BYTES - base.length)
        assertTrue(state.newEndpoint(token, longest))
        assertEquals(longest, state.endpoint)
        assertTrue(state.newEndpoint(token, longest + "x"))
        assertTrue(state.tooLongEndpoint)
        assertNull(state.endpoint)
        assertFalse(state.needsDiscovery)
        assertEquals(mapOf<String, Any>("unavailable" to "endpoint"), state.snapshot())
        // Multi-byte characters count as their UTF-8 bytes.
        assertTrue(state.newEndpoint(token, base + "é".repeat(250)))
        assertTrue(state.tooLongEndpoint)
        assertTrue(state.newEndpoint(token, "https://push.example/up/b"))
        assertFalse(state.tooLongEndpoint)
        assertEquals(mapOf<String, Any>("token" to "https://push.example/up/b"), state.snapshot())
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
    fun afterAFailedRegistrationOnlyARequestRegistersAgain() {
        state.useDistributor("io.heckel.ntfy")
        assertTrue(state.shouldRegister(request = false, sent = null))
        val first = token()
        // One REGISTER per token unless Dart asks again.
        assertFalse(state.shouldRegister(request = false, sent = first))
        assertTrue(state.shouldRegister(request = true, sent = first))
        assertTrue(state.registrationFailed(first))
        // The change reported after the failure refreshes without a request.
        assertFalse(state.shouldRegister(request = false, sent = first))
        assertTrue(state.shouldRegister(request = true, sent = first))
        // Dart's retry registers with a new token; the failure stays until an
        // endpoint arrives, so the retries keep backing off.
        val second = token()
        assertTrue(second != first)
        assertEquals(true, state.snapshot()["failed"])
        assertFalse(state.shouldRegister(request = false, sent = second))
        assertTrue(state.newEndpoint(second, "https://push.example/up/b"))
        assertEquals(mapOf<String, Any>("token" to "https://push.example/up/b"), state.snapshot())
    }

    @Test
    fun anEndpointIsRegisteredAgainOncePerProcess() {
        state.useDistributor("io.heckel.ntfy")
        val token = token()
        assertTrue(state.newEndpoint(token, "https://push.example/up/a"))
        // A process that has sent nothing yet registers again with the same token.
        assertTrue(state.shouldRegister(request = false, sent = null))
        assertEquals(token, token())
        assertFalse(state.shouldRegister(request = false, sent = token))
        assertFalse(state.shouldRegister(request = true, sent = token))
        // A distributor that lost the registration answers with a new endpoint.
        assertTrue(state.newEndpoint(token, "https://push.example/up/b"))
        assertEquals("https://push.example/up/b", state.endpoint)
        assertTrue(state.needsDiscovery)
    }

    @Test
    fun anOutageLeavesAnEndpointRegisteredOncePerProcess() {
        state.useDistributor("io.heckel.ntfy")
        val token = token()
        assertTrue(state.newEndpoint(token, "https://push.example/up/a"))
        assertTrue(state.temporarilyUnavailable(token))
        // A process that has sent nothing yet still registers, request or not.
        assertTrue(state.shouldRegister(request = false, sent = null))
        assertEquals(token, token())
        // Once sent, Dart's retries, a resume or a tap send nothing more.
        assertFalse(state.shouldRegister(request = true, sent = token))
        assertFalse(state.shouldRegister(request = false, sent = token))
        // The distributor sends the endpoint again when its server is back.
        assertTrue(state.newEndpoint(token, "https://push.example/up/a"))
        assertNull(state.snapshot()["failed"])
        assertFalse(state.shouldRegister(request = true, sent = token))
    }

    @Test
    fun theEndpointSentAfterAnOutageClearsTheFailure() {
        state.useDistributor("io.heckel.ntfy")
        val token = token()
        val gateway = "https://push.example/_matrix/push/v1/notify"
        state.newEndpoint(token, "https://push.example/up/a")
        state.discovered("https://push.example/up/a", Discovery.Gateway(gateway))
        assertTrue(state.temporarilyUnavailable(token))
        assertEquals(true, state.snapshot()["failed"])
        // The server is back: the distributor sends the same endpoint again.
        assertTrue(state.newEndpoint(token, "https://push.example/up/a"))
        assertEquals(mapOf<String, Any>("token" to "https://push.example/up/a", "gateway" to gateway), state.snapshot())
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
