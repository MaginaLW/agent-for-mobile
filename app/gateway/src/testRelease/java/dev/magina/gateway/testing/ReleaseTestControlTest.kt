package dev.magina.gateway.testing

import dev.magina.gateway.core.ApprovalChannel
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test

class ReleaseTestControlTest {
    @Test
    fun `release test control remains inert for both owned target clicks and Enter with input digest`() {
        val attempts = listOf(
            TestConfirmationAttempt("abc123def456", "ui_action", "click", "dev.magina.testtarget"),
            TestConfirmationAttempt(
                "abc123def456", "press_key", "enter", "com.tencent.mm",
                inputLength = 19, inputSha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            ),
        )
        for (attempt in attempts) {
            var captured = false; var home = false
            val control = ReleaseTestControl()
            val session = control.onConfirmationShown(attempt) { captured = true; TestConfirmationCapture(byteArrayOf(1), true, 1) }
            control.onConfirmationDecision(session, TestConfirmationDecision.ALLOWED, ApprovalChannel.OVERLAY)
            control.afterAllowed(session, attempt, { home = true; true }) { TestForeground(true, "launcher") }
            assertFalse(session.armed); assertNull(session.confirmId); assertFalse(captured); assertFalse(home)
        }
    }
}
