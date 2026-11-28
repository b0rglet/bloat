package dev.slopbot.desktop_services

import java.util.Base64
import javax.crypto.KeyGenerator
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

// The record format and its checks, with a software AES key in place of the
// Android Keystore key. Keystore itself is exercised on a device.
class ProtectedStoreTest {
    private class MemoryFile : RecordFile {
        val values = mutableMapOf<String, String>()
        var writable = true

        override fun get(name: String) = values[name]

        override fun put(name: String, value: String): Boolean {
            if (!writable) return false
            values[name] = value
            return true
        }

        override fun remove(name: String): Boolean {
            if (!writable) return false
            values.remove(name)
            return true
        }
    }

    private val file = MemoryFile()
    private val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
    private val store = ProtectedStore(file) { key }

    @Test
    fun valuesRoundTripWithoutPlaintextAtRest() {
        assertNull(store.read("account"))
        store.write("account", "secret é")
        assertEquals("secret é", store.read("account"))
        assertFalse(file.values.getValue("account").contains("secret"))
        val first = file.values.getValue("account")
        store.write("account", "secret é")
        assertNotEquals(first, file.values.getValue("account"), "every write uses a fresh IV")
        store.delete("account")
        assertNull(store.read("account"))
    }

    @Test
    fun recordsAreBoundToTheirName() {
        store.write("first", "one")
        file.values["second"] = file.values.getValue("first")
        assertFailsWith<StoreFailure> { store.read("second") }.also {
            assertEquals("failed", it.code)
        }
        assertTrue(file.values.containsKey("second"), "a damaged record is reported, not deleted")
    }

    @Test
    fun damagedRecordsFailWithoutReturningData() {
        store.write("account", "value")
        val sealed = Base64.getDecoder().decode(file.values.getValue("account"))
        sealed[sealed.size - 1] = (sealed[sealed.size - 1].toInt() xor 1).toByte()
        file.values["account"] = Base64.getEncoder().encodeToString(sealed)
        assertEquals("failed", assertFailsWith<StoreFailure> { store.read("account") }.code)
        for (stored in listOf("not base64!", "", Base64.getEncoder().encodeToString(byteArrayOf(2) + ByteArray(40)))) {
            file.values["account"] = stored
            assertEquals("failed", assertFailsWith<StoreFailure> { store.read("account") }.code)
        }
        val otherKey = ProtectedStore(file) { KeyGenerator.getInstance("AES").apply { init(256) }.generateKey() }
        store.write("account", "value")
        assertEquals("failed", assertFailsWith<StoreFailure> { otherKey.read("account") }.code)
    }

    @Test
    fun keysAndValuesFollowTheWindowsLimits() {
        for (name in listOf("", "desktop_services.internal", "k".repeat(ProtectedStore.MAX_KEY + 1))) {
            assertEquals("invalidInput", assertFailsWith<StoreFailure> { store.write(name, "v") }.code)
            assertEquals("invalidInput", assertFailsWith<StoreFailure> { store.read(name) }.code)
        }
        store.write("k".repeat(ProtectedStore.MAX_KEY), "v".repeat(ProtectedStore.MAX_VALUE))
        assertEquals(
            "invalidInput",
            assertFailsWith<StoreFailure> { store.write("k", "v".repeat(ProtectedStore.MAX_VALUE + 1)) }.code,
        )
    }

    @Test
    fun failedCommitsAreReported() {
        store.write("account", "value")
        file.writable = false
        assertEquals("failed", assertFailsWith<StoreFailure> { store.write("account", "new") }.code)
        assertEquals("failed", assertFailsWith<StoreFailure> { store.delete("account") }.code)
        assertEquals("value", store.read("account"))
    }
}
