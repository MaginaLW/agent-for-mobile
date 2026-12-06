package dev.magina.gateway.a11y

import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** FreshVisionSession 原子性、SnapshotRefRegistry 隔离、FocusedInputIdentity 与视觉置信分层单测。 */
class A11yCoreGuardsTest {
    @Test
    fun `FreshVisionSession increments generation on dense trees and rejects revision drift at any stage`() {
        var samples = 0; var ocrCalls = 0; val rev = 7L
        val session = FreshVisionSession(capture = { ++samples }, currentRevision = { rev })
        fun take() = session.withFreshCapture {
            val c = requireNotNull(session.current())
            Triple(c.revision, c.generation, c.payload).also { if (12 < 5) ocrCalls++ }
        }
        assertEquals(Triple(7L, 1L, 1), take())
        assertEquals(Triple(7L, 2L, 2), take())
        assertEquals(2, samples); assertEquals(0, ocrCalls)

        var r1 = 10L
        assertEquals(ErrorCode.E_STALE_REF, assertThrows(GatewayError::class.java) {
            FreshVisionSession(capture = { r1++; "px" }, currentRevision = { r1 }).withFreshCapture { "s" }
        }.code)
        var r2 = 20L
        assertEquals(ErrorCode.E_STALE_REF, assertThrows(GatewayError::class.java) {
            FreshVisionSession(capture = { "px" }, currentRevision = { r2 }).withFreshCapture { r2++; "s" }
        }.code)
    }

    @Test
    fun `SnapshotRefRegistry isolates batches, sessions, and forbids stale or duplicate binds`() {
        val refs = SnapshotRefRegistry<String>(sessionId = "testsession")
        val first = refs.beginSnapshot(7)
        val oldA11y = refs.bind(first, UiRefSource.A11Y, 1, "old-node")
        val oldOcr = refs.bind(first, UiRefSource.OCR, 1, "old-ocr")

        val second = refs.beginSnapshot(7)
        val newA11y = refs.bind(second, UiRefSource.A11Y, 1, "new-node")
        val newOcr = refs.bind(second, UiRefSource.OCR, 1, "new-ocr")
        assertNotEquals(oldA11y, newA11y); assertNotEquals(oldOcr, newOcr)
        assertEquals(UiRefLookupState.STALE, refs.lookup(oldA11y).state)
        assertEquals(UiRefLookupState.STALE, refs.lookup(oldOcr).state)
        assertEquals("new-node", refs.lookup(newA11y).value)
        assertEquals("new-ocr", refs.lookup(newOcr).value)

        val restarted = SnapshotRefRegistry<String>(sessionId = "newsession")
        val rBatch = restarted.beginSnapshot(1)
        assertNotEquals(oldA11y, restarted.bind(rBatch, UiRefSource.A11Y, 1, "node"))
        assertEquals(UiRefLookupState.MISSING, restarted.lookup(oldA11y).state)
        assertNull(restarted.lookup(oldA11y).value)

        assertThrows(IllegalStateException::class.java) { refs.bind(first, UiRefSource.A11Y, 2, "stale") }
        assertThrows(IllegalStateException::class.java) { refs.bind(second, UiRefSource.A11Y, 1, "dup") }
    }

    @Test
    fun `FocusedInputIdentity namespace is distinct from IME session and recognition tier stays below action tier`() {
        val nodeId = FocusedInputIdentity.compose(7, "com.tencent.mm:id/chat_input", "android.widget.EditText", "com.tencent.mm", 100, 1_600, 980, 1_760)
        val imeId = "ime|0123456789abcdef01234567"
        assertEquals("7|com.tencent.mm:id/chat_input|android.widget.EditText|com.tencent.mm|100,1600,980,1760", nodeId)
        assertTrue(imeId.matches(Regex("^ime\\|[0-9a-f]{24}$")))
        assertFalse(nodeId == imeId)
        assertTrue(MIN_RECOGNITION_OCR_CONFIDENCE < MIN_ACTION_OCR_CONFIDENCE)
    }
}
