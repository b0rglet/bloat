package dev.slopbot.bloat.push

import java.net.URI
import java.net.URISyntaxException
import org.json.JSONException
import org.json.JSONObject

/**
 * The UnifiedPush Android protocol (AND_3, with AND_2's extras for older
 * distributors), implemented here instead of through the connector library,
 * which would add Tink and protobuf for Web Push decryption that Matrix
 * gateways do not use: they forward the homeserver's JSON unencrypted.
 * https://unifiedpush.org/developers/spec/android/
 */
internal object UnifiedPushProtocol {
    const val REGISTER = "org.unifiedpush.android.distributor.REGISTER"
    const val UNREGISTER = "org.unifiedpush.android.distributor.UNREGISTER"
    const val MESSAGE_ACK = "org.unifiedpush.android.distributor.MESSAGE_ACK"
    const val NEW_ENDPOINT = "org.unifiedpush.android.connector.NEW_ENDPOINT"
    const val REGISTRATION_FAILED = "org.unifiedpush.android.connector.REGISTRATION_FAILED"
    const val MESSAGE = "org.unifiedpush.android.connector.MESSAGE"
    const val UNREGISTERED = "org.unifiedpush.android.connector.UNREGISTERED"
    const val TEMP_UNAVAILABLE = "org.unifiedpush.android.connector.TEMP_UNAVAILABLE"
    const val FEATURE_BYTES_MESSAGE = "org.unifiedpush.android.distributor.feature.BYTES_MESSAGE"
    const val DUMMY_APP = "org.unifiedpush.dummy_app"
    const val LINK_URI = "unifiedpush://link"

    const val EXTRA_TOKEN = "token"
    const val EXTRA_ID = "id"
    const val EXTRA_ENDPOINT = "endpoint"
    const val EXTRA_BYTES = "bytesMessage"
    const val EXTRA_PI = "pi"

    /** The spec names it `useDistributor`; connector 3.3.6 reads `newDistributor`. */
    val EXTRA_NEXT_DISTRIBUTOR = listOf("useDistributor", "newDistributor")
}

/** Where a distributor's server relays Matrix pushes, if it does. */
internal sealed interface Discovery {
    data class Gateway(val url: String) : Discovery

    /** The server answered and has no Matrix gateway. */
    data object None : Discovery

    /** No usable answer; try again later. */
    data object Failed : Discovery
}

internal object GatewayDiscovery {
    private const val PATH = "/_matrix/push/v1/notify"
    private val loopback = setOf("localhost", "127.0.0.1", "[::1]")

    /**
     * The gateway to ask: the endpoint's scheme, host and port with the Matrix
     * notify path. Plain HTTP is allowed only on a loopback address, for local
     * tests; the native library applies the same rule to the pusher.
     */
    fun url(endpoint: String): String? {
        val uri = try {
            URI(endpoint)
        } catch (_: URISyntaxException) {
            return null
        }
        val host = uri.host ?: return null
        if (uri.rawUserInfo != null || !(uri.scheme == "https" || uri.scheme == "http" && host in loopback)) {
            return null
        }
        return URI(uri.scheme, null, host, uri.port, PATH, null, null).toString()
    }

    /** Interprets the GET response; 401 to 406 mean the server has no gateway, as Element X treats them. */
    fun result(url: String, status: Int, body: String?): Discovery = when {
        status == 200 -> try {
            val gateway = JSONObject(body.orEmpty()).optJSONObject("unifiedpush")?.optString("gateway")
            if (gateway == "matrix") Discovery.Gateway(url) else Discovery.None
        } catch (_: JSONException) {
            Discovery.None
        }
        status in 401..406 -> Discovery.None
        else -> Discovery.Failed
    }
}

/** A small key-value store, SharedPreferences on the device. */
internal interface PushStore {
    fun get(key: String): String?

    fun put(values: Map<String, String?>)
}

/**
 * The registration with the chosen distributor. Each registration has a
 * random token; only intents carrying the current token are accepted, as the
 * spec requires, since distributors need not identify themselves.
 */
internal class UnifiedPushState(private val store: PushStore) {
    companion object {
        /** Matrix limits a pusher's pushkey, which is the endpoint, to 512 bytes. */
        const val MAX_ENDPOINT_BYTES = 512
    }

    val distributor: String? get() = store.get("distributor")
    val token: String? get() = store.get("token")
    val endpoint: String? get() = store.get("endpoint")

    private fun reset(extra: Map<String, String?> = emptyMap()) =
        store.put(
            mapOf("token" to null, "endpoint" to null, "gateway" to null, "failed" to null, "tooLong" to null) + extra,
        )

    /** Switches distributor; any registration with the previous one is dropped. */
    fun useDistributor(name: String) {
        if (name != distributor) reset(mapOf("distributor" to name))
    }

    fun forgetDistributor() = reset(mapOf("distributor" to null))

    /**
     * The token to register with, made fresh after a failure or unregistration.
     * A failure stays recorded until an endpoint arrives.
     */
    fun registrationToken(newToken: () -> String): String =
        token ?: newToken().also { store.put(mapOf("token" to it)) }

    fun owns(token: String?) = token != null && token == this.token

    /**
     * Whether a registration should send REGISTER now, given the token already
     * [sent] in this process.
     *
     * With an endpoint, its token is registered again once per process, as
     * the spec asks, whatever the [request] or a recorded failure, so a
     * distributor that lost the registration answers with a new endpoint.
     * After [temporarilyUnavailable] the failure clears when the distributor
     * sends NEW_ENDPOINT again once its server is back ([newEndpoint]).
     *
     * Without an endpoint, one REGISTER is sent per token unless Dart asks
     * again. After a failure only such a [request] registers; Dart makes one
     * when it retries with backoff, when Bloat resumes or when the person
     * taps. The change a failure reports therefore cannot ask a distributor
     * that keeps failing again at once.
     */
    fun shouldRegister(request: Boolean, sent: String?): Boolean = when {
        endpoint != null -> token != sent
        store.get("failed") == "true" -> request
        else -> request || token == null || token != sent
    }

    /**
     * Records the distributor's endpoint. One too long to be a Matrix pushkey
     * replaces the current endpoint with [tooLongEndpoint], which Dart reports.
     * Any endpoint clears a failure: the distributor sends the same one again
     * when its server is back after [temporarilyUnavailable].
     */
    fun newEndpoint(token: String?, endpoint: String?): Boolean {
        if (!owns(token) || endpoint.isNullOrEmpty()) return false
        if (endpoint.toByteArray().size > MAX_ENDPOINT_BYTES) {
            store.put(mapOf("endpoint" to null, "gateway" to null, "failed" to null, "tooLong" to "true"))
        } else if (endpoint != this.endpoint || tooLongEndpoint) {
            store.put(mapOf("endpoint" to endpoint, "gateway" to null, "failed" to null, "tooLong" to null))
        } else {
            store.put(mapOf("failed" to null))
        }
        return true
    }

    /** The distributor's last endpoint was longer than [MAX_ENDPOINT_BYTES]. */
    val tooLongEndpoint: Boolean get() = store.get("tooLong") == "true"

    /** A failed registration uses a new token next time, unless it already has an endpoint. */
    fun registrationFailed(token: String?): Boolean {
        if (!owns(token) || endpoint != null) return false
        store.put(mapOf("token" to null, "failed" to "true"))
        return true
    }

    fun temporarilyUnavailable(token: String?): Boolean {
        if (!owns(token)) return false
        store.put(mapOf("failed" to "true"))
        return true
    }

    /** The distributor dropped this registration, possibly naming another to use. */
    fun unregistered(token: String?, next: String?): Boolean {
        if (!owns(token)) return false
        if (next.isNullOrEmpty()) reset() else reset(mapOf("distributor" to next))
        return true
    }

    fun discovered(endpoint: String, result: Discovery) {
        if (endpoint != this.endpoint) return
        when (result) {
            is Discovery.Gateway -> store.put(mapOf("gateway" to result.url, "failed" to null))
            Discovery.None -> store.put(mapOf("gateway" to "", "failed" to null))
            Discovery.Failed -> store.put(mapOf("failed" to "true"))
        }
    }

    /** True when the endpoint's gateway is still unknown. */
    val needsDiscovery: Boolean get() = endpoint != null && store.get("gateway") == null

    /**
     * Whether a registration should look the gateway up now. After a failed
     * lookup only a [request] does, which Dart makes when it retries with
     * backoff or the person taps, so failures cannot retry each other at once.
     */
    fun shouldDiscover(request: Boolean): Boolean =
        needsDiscovery && (request || store.get("failed") != "true")

    /**
     * The state Dart reads: `token` is the endpoint, which Matrix uses as the
     * push key; `noGateway` means its server answered without a Matrix gateway.
     */
    fun snapshot(): Map<String, Any> = buildMap {
        endpoint?.let { put("token", it) }
        when (val gateway = store.get("gateway")) {
            null -> {}
            "" -> put("noGateway", true)
            else -> put("gateway", gateway)
        }
        if (store.get("failed") == "true") put("failed", true)
        if (tooLongEndpoint) put("unavailable", "endpoint")
    }
}
