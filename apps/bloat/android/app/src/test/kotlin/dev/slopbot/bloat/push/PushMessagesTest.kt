package dev.slopbot.bloat.push

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class PushMessagesTest {
    private val account = "0123456789abcdef0123456789abcdef"

    private fun body(
        event: String? = "\$event",
        room: String = "!room:example.org",
        scope: String? = account,
        unread: Int? = 2,
    ): ByteArray {
        val counts = unread?.let { """"counts":{"unread":$it},""" } ?: ""
        val eventField = event?.let { """"event_id":"$it",""" } ?: ""
        val payload = scope?.let { ""","default_payload":{"bloat_account":"$it"}""" } ?: ""
        return """
            {"notification":{$eventField"room_id":"$room",$counts"prio":"high",
            "devices":[{"app_id":"dev.slopbot.bloat","pushkey":"https://push.example/up/x",
            "data":{"format":"event_id_only"$payload}}]}}
        """.trimIndent().toByteArray()
    }

    @Test
    fun gatewayBodiesNameTheAccountRoomAndEvent() {
        assertEquals(
            PushMessage.Show(PushTarget(account, "!room:example.org", "\$event")),
            PushMessages.fromGatewayBody(body()),
        )
    }

    @Test
    fun countUpdatesWithNothingUnreadClearTheAccount() {
        assertEquals(PushMessage.Clear(account), PushMessages.fromGatewayBody(body(event = null, unread = 0)))
        assertNull(PushMessages.fromGatewayBody(body(event = null, unread = 3)))
        assertNull(PushMessages.fromGatewayBody(body(event = null, unread = null)))
    }

    @Test
    fun malformedOrForeignPushesAreIgnored() {
        for (bad in listOf(
            body(scope = null),
            body(scope = "ABCDEF0123456789abcdef0123456789"),
            body(scope = "short"),
            body(room = "#alias:example.org"),
            body(event = "not-an-event"),
            body(event = "$" + "x".repeat(255)),
            "not json".toByteArray(),
            """{"notification":"text"}""".toByteArray(),
            "{}".toByteArray(),
        )) {
            assertNull(PushMessages.fromGatewayBody(bad), String(bad))
        }
    }

    @Test
    fun firebaseDataMessagesUseTheSameFields() {
        val data = mapOf(
            "bloat_account" to account,
            "room_id" to "!room:example.org",
            "event_id" to "\$event",
            "unread" to "1",
        )
        assertEquals(
            PushMessage.Show(PushTarget(account, "!room:example.org", "\$event")),
            PushMessages.fromData(data),
        )
        assertEquals(
            PushMessage.Clear(account),
            PushMessages.fromData(mapOf("bloat_account" to account, "unread" to "0")),
        )
        assertNull(PushMessages.fromData(data - "bloat_account"))
    }
}
