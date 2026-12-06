package dev.magina.gateway.tools

import android.graphics.Rect
import dev.magina.gateway.a11y.IntRect
import dev.magina.gateway.core.FocusIdentity
import dev.magina.gateway.core.IdentitySource
import dev.magina.gateway.core.InputCommitEvidence
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** 焦点身份通道边界、三档焦点优先级、元数据契约与输入读回脱敏单测。 */
class UiToolsTest {
    private val nodeId = "7|com.tencent.mm:id/chat_input|android.widget.EditText|com.tencent.mm|10,20,100,80"
    private val imeId = "ime|0123456789abcdef01234567"

    private fun snap(identity: FocusIdentity?) = UiTools.FocusedInputSnapshot(identity?.a11yInputId, null, null, identity)

    @Test
    fun `nodeUsableForAction allows only valid A11Y identity`() {
        assertTrue(snap(FocusIdentity.of(nodeId, imeId)).nodeUsableForAction)
        assertFalse(snap(FocusIdentity.of(null, imeId)).nodeUsableForAction)
        assertFalse(snap(FocusIdentity.ofCursorAnchor(20, imeId)).nodeUsableForAction)
        assertFalse(snap(null).nodeUsableForAction)
    }

    @Test
    fun `chooseFocusedInputSnapshot prioritizes A11Y over IME_CURSOR_ANCHOR over IME_ONLY`() {
        var calls = 0
        val resolve: () -> CursorAnchorFocus? = { calls++; CursorAnchorFocus(imeId, 20, "right", Rect()) }

        val a11y = UiTools.chooseFocusedInputSnapshot(nodeId, "hello", Rect(), imeId, true, resolve)
        assertEquals(0, calls)
        assertEquals(IdentitySource.A11Y, a11y.identity?.source)
        assertTrue(a11y.nodeUsableForAction)
        assertNull(a11y.windowId)

        val anchor = UiTools.chooseFocusedInputSnapshot(null, null, null, imeId, true, resolve)
        assertEquals(1, calls)
        assertEquals(IdentitySource.IME_CURSOR_ANCHOR, anchor.identity?.source)
        assertNull(anchor.a11yId)
        assertEquals(20, anchor.windowId)
        assertEquals("right", anchor.windowPane)
        assertFalse(anchor.nodeUsableForAction)

        val disabled = UiTools.chooseFocusedInputSnapshot(null, null, null, imeId, false, resolve)
        assertEquals(1, calls)
        assertEquals(IdentitySource.IME_ONLY, disabled.identity?.source)
        assertNull(disabled.bounds)

        val fallback = UiTools.chooseFocusedInputSnapshot(null, null, null, imeId, true) { null }
        assertEquals(IdentitySource.IME_ONLY, fallback.identity?.source)
        assertNull(fallback.windowId)
    }

    @Test
    fun `attachFocusedInputMetadata emits exact IME_CURSOR_ANCHOR and IME_ONLY contracts`() {
        val anchorJson = UiTools.attachFocusedInputMetadata(
            JSONObject(), null, FocusIdentity.ofCursorAnchor(20, imeId)!!, IntRect(1048, 1834, 2578, 1946), 20, "right",
        )
        assertEquals("ime_cursor_anchor", anchorJson.getString("focused_identity_source"))
        assertTrue(anchorJson.isNull("focused_input_id"))
        val arr = anchorJson.getJSONArray("focused_input_bounds")
        assertEquals(listOf(1048, 1834, 2578, 1946), List(4) { arr.getInt(it) })
        assertEquals(20, anchorJson.getInt("focused_input_window_id"))
        assertEquals("right", anchorJson.getString("focused_input_pane"))

        val imeOnlyJson = UiTools.attachFocusedInputMetadata(
            JSONObject(), null, FocusIdentity.of(null, imeId)!!, null, null, null,
        )
        assertEquals("ime_only", imeOnlyJson.getString("focused_identity_source"))
        assertTrue(imeOnlyJson.isNull("focused_input_bounds") && imeOnlyJson.isNull("focused_input_window_id") && imeOnlyJson.isNull("focused_input_pane"))
    }

    @Test
    fun `readback mismatch error contains only lengths and sha256 hashes`() {
        val expected = "预期秘密输入-9bd2"
        val actual = "App 改写后的秘密输入-4ca1"
        val msg = inputVerificationMismatchMessage(expected, actual)
        assertFalse(msg.contains(expected) || msg.contains(actual))
        assertTrue(msg.contains("期望长度=${expected.length}") && msg.contains("实际长度=${actual.length}"))
        assertTrue(msg.contains(InputCommitEvidence.sha256(expected)) && msg.contains(InputCommitEvidence.sha256(actual)))
    }
}
