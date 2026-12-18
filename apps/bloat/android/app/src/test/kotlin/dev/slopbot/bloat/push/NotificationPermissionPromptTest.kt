package dev.slopbot.bloat.push

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class NotificationPermissionPromptTest {
    @Test
    fun concurrentAccountsAndPassiveRefreshWaitForOneAnswer() {
        val prompt = NotificationPermissionPrompt()
        var requests = 0
        val results = mutableListOf<Pair<String, Boolean>>()
        fun register(account: String, request: Boolean) =
            prompt.waitForResult(request, { requests++ }) { results += account to it }

        assertFalse(register("passive", false))
        assertTrue(register("first", true))
        assertTrue(register("second", true))
        assertTrue(register("refresh", false))
        assertEquals(1, requests)
        assertTrue(results.isEmpty())
        var recorded = 0
        prompt.complete(intArrayOf(0)) { recorded++ }
        prompt.complete(intArrayOf(0)) { recorded++ }
        assertEquals(1, recorded)
        assertEquals(listOf("first" to true, "second" to true, "refresh" to true), results)
        assertFalse(register("after", false))
    }

    @Test
    fun activityLossReleasesWaitersWithoutFakingAPermissionAnswer() {
        val prompt = NotificationPermissionPrompt()
        val results = mutableListOf<Boolean>()
        var requests = 0
        repeat(2) {
            assertTrue(prompt.waitForResult(true, { requests++ }) { results.add(it) })
        }
        prompt.cancel()
        assertEquals(listOf(false, false), results)
        assertTrue(prompt.waitForResult(true, { requests++ }) { results.add(it) })
        assertEquals(2, requests)
        prompt.complete(intArrayOf(0)) {}
        assertEquals(listOf(false, false, true), results)
    }

    @Test
    fun interruptedDialogIsRetryableAndOnlyARealDenialCountsAsAnAnswer() {
        val prompt = NotificationPermissionPrompt()
        val results = mutableListOf<Boolean>()
        var recorded = 0
        repeat(2) { assertTrue(prompt.waitForResult(true, {}) { results.add(it) }) }
        prompt.complete(intArrayOf()) { recorded++ }
        assertEquals(0, recorded)
        assertEquals(listOf(false, false), results)
        assertTrue(prompt.waitForResult(true, {}) { results.add(it) })
        prompt.complete(intArrayOf(-1)) { recorded++ }
        assertEquals(1, recorded)
        assertEquals(listOf(false, false, true), results)
    }

    @Test
    fun requestFailureReleasesWaitersAndAllowsAnotherRequest() {
        val prompt = NotificationPermissionPrompt()
        val results = mutableListOf<Boolean>()
        assertTrue(prompt.waitForResult(true, { error("no activity") }) { results.add(it) })
        assertEquals(listOf(false), results)
        assertFalse(prompt.waitForResult(false, {}) { results.add(it) })
        assertTrue(prompt.waitForResult(true, {}) { results.add(it) })
        prompt.complete(intArrayOf(0)) {}
        assertEquals(listOf(false, true), results)
    }
}
