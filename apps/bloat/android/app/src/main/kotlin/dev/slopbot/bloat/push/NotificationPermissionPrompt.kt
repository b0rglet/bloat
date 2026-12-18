package dev.slopbot.bloat.push

/** One system prompt per app, even when several accounts restore at once.
 * All calls and replies run on the platform thread. */
internal class NotificationPermissionPrompt {
    private val waiters = mutableListOf<(Boolean) -> Unit>()

    /** Returns false when there is no prompt to wait for. A registration that
     * would not start a prompt itself must still wait for one already open. */
    fun waitForResult(canRequest: Boolean, request: () -> Unit, resume: (Boolean) -> Unit): Boolean {
        val first = waiters.isEmpty()
        if (first && !canRequest) return false
        waiters += resume
        if (first) {
            try {
                request()
            } catch (_: RuntimeException) {
                // An activity that is closing can refuse to show the dialog.
                cancel()
            }
        }
        return true
    }

    /** Android reports an interrupted dialog with no grant results. */
    fun complete(grantResults: IntArray, recordAnswer: () -> Unit) {
        if (waiters.isEmpty()) return
        val answered = grantResults.isNotEmpty()
        if (answered) recordAnswer()
        finish(answered)
    }

    fun cancel() = finish(answered = false)

    private fun finish(answered: Boolean) {
        val pending = waiters.toList()
        waiters.clear()
        pending.forEach { it(answered) }
    }
}
