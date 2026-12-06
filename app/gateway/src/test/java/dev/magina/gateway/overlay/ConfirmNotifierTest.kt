package dev.magina.gateway.overlay

import android.app.PendingIntent
import dev.magina.gateway.core.ApprovalChannel
import dev.magina.gateway.core.ApprovalChannelRecorder
import dev.magina.gateway.core.ApprovalOutcome
import dev.magina.gateway.core.ConfirmApprovalArbiter
import java.util.concurrent.CompletableFuture
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class ConfirmNotifierTest {
    @Before fun setUp() = ConfirmApprovalArbiter.resetForTest()
    @After fun tearDown() = ConfirmApprovalArbiter.resetForTest()

    @Test
    fun `decision receiver blocks forged allow, preserves visible overlay approval, and accepts one-way deny`() {
        val f1 = CompletableFuture<Boolean>()
        val rec1 = ApprovalChannelRecorder(f1::complete)
        ConfirmApprovalArbiter.open("c-a", "n-a") { rec1.decide(ApprovalChannel.NOTIFICATION, it) }

        assertNull(decideFromNotification("c-a", "n-a", allowed = true))
        assertFalse(f1.isDone)
        assertTrue(ConfirmApprovalArbiter.isPending)
        assertNull(rec1.winner())
        // 拒绝伪造 allow 后，悬浮卡批准仍有效
        assertTrue(rec1.decide(ApprovalChannel.OVERLAY, allowed = true))
        assertTrue(f1.get())
        assertEquals(ApprovalChannel.OVERLAY, rec1.winner())

        ConfirmApprovalArbiter.resetForTest()
        val f2 = CompletableFuture<Boolean>()
        val rec2 = ApprovalChannelRecorder(f2::complete)
        ConfirmApprovalArbiter.open("c-b", "n-b") { rec2.decide(ApprovalChannel.NOTIFICATION, it) }
        assertEquals(ApprovalOutcome.ACCEPTED, decideFromNotification("c-b", "n-b", allowed = false))
        assertFalse(f2.get())
        assertEquals(ApprovalChannel.NOTIFICATION, rec2.winner())
    }

    @Test
    fun `notification exposes deny and details only with immutable one-shot cancel-current pending intent specs`() {
        assertEquals(listOf(ConfirmNotificationAction.DENY, ConfirmNotificationAction.DETAILS), confirmNotificationActions())
        confirmNotificationActions().forEach { act ->
            val spec = confirmNotificationPendingIntentSpec("confirmation-a", act)
            assertTrue(spec.flags and PendingIntent.FLAG_IMMUTABLE != 0)
            assertTrue(spec.flags and PendingIntent.FLAG_CANCEL_CURRENT != 0)
            assertTrue(spec.flags and PendingIntent.FLAG_ONE_SHOT != 0)
            assertEquals(0, spec.flags and PendingIntent.FLAG_UPDATE_CURRENT)
        }
        val denyA = confirmNotificationPendingIntentSpec("confirmation/a", ConfirmNotificationAction.DENY)
        val denyB = confirmNotificationPendingIntentSpec("confirmation%2Fa", ConfirmNotificationAction.DENY)
        val detailsA = confirmNotificationPendingIntentSpec("confirmation/a", ConfirmNotificationAction.DETAILS)
        assertEquals(denyA.requestCode, denyB.requestCode)
        assertNotEquals(denyA.dataUri, denyB.dataUri)
        assertNotEquals(denyA.requestCode, detailsA.requestCode)
        assertNotEquals(denyA.dataUri, detailsA.dataUri)
        assertEquals(denyA, confirmNotificationPendingIntentSpec("confirmation/a", ConfirmNotificationAction.DENY))
    }
}
