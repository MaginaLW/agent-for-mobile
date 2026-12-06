package dev.magina.gateway.ime

import android.text.InputType
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.ExtractedText
import android.view.inputmethod.InputConnection
import java.lang.reflect.Proxy
import java.util.concurrent.Executor
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class GatewayImeTest {
    private val direct = Executor { it.run() }
    private var commits = 0

    @After fun cleanup() { ImeBridge.finishSession(); commits = 0 }

    private fun startSession(id: String = "sess-1", pkg: String = "com.tencent.mm", inputType: Int = InputType.TYPE_CLASS_TEXT, conn: InputConnection?): ImeSessionIdentity {
        ImeBridge.startSession(id, pkg, ImeEditorContract(inputType, 0x04, 0, null, fieldId = 0x7f090042)) { conn }
        return requireNotNull(ImeBridge.session())
    }

    private fun cursorConn(onFiltered: (Int, Int) -> Boolean = { _, _ -> true }, onLegacy: (Int) -> Boolean = { true }): Pair<InputConnection, MutableList<List<Int>>> {
        val calls = mutableListOf<List<Int>>()
        val proxy = Proxy.newProxyInstance(InputConnection::class.java.classLoader, arrayOf(InputConnection::class.java)) { _, m, args ->
            check(m.name == "requestCursorUpdates") { "Unexpected call: ${m.name}" }
            val a = requireNotNull(args).map { it as Int }
            calls += a
            if (a.size == 2) onFiltered(a[0], a[1]) else onLegacy(a[0])
        } as InputConnection
        return proxy to calls
    }

    private fun commitConn(field: ExtractedText? = null, afterCursor: String = ""): InputConnection =
        Proxy.newProxyInstance(InputConnection::class.java.classLoader, arrayOf(InputConnection::class.java)) { _, m, _ ->
            when (m.name) {
                "getExtractedText" -> field
                "getTextAfterCursor" -> afterCursor
                "commitText" -> { commits++; true }
                "beginBatchEdit", "endBatchEdit", "performContextMenuAction" -> true
                else -> when (m.returnType) {
                    java.lang.Boolean.TYPE -> false
                    java.lang.Integer.TYPE -> 0
                    else -> null
                }
            }
        } as InputConnection

    @Test
    fun `session id generator and enter strategy follow Android editor contracts`() {
        val gen = ImeSessionIdGenerator()
        val id1 = gen.next("com.tencent.mm", 17, "chat_input", 1, 4)!!
        val id2 = gen.next("com.tencent.mm", 17, "chat_input", 1, 4)!!
        assertNotEquals(id1, id2)
        assertTrue(id1.startsWith("ime|") && !id1.contains("chat_input"))
        assertNull(gen.next(null, 17, "chat_input", 1, 4))

        fun strat(inputType: Int, imeOptions: Int) = ImeEditorContract(inputType, imeOptions, 0, null).enterStrategy
        assertEquals(EnterStrategy.EDITOR_ACTION, strat(0x00004001, EditorInfo.IME_ACTION_SEND)) // 微信单行发送
        assertEquals(EnterStrategy.KEY_EVENT, strat(0x00004001, EditorInfo.IME_ACTION_SEND or EditorInfo.IME_FLAG_NO_ENTER_ACTION))
        assertEquals(EnterStrategy.KEY_EVENT, strat(0x00004001, EditorInfo.IME_ACTION_NONE))
        assertEquals(EnterStrategy.KEY_EVENT, strat(0x00004001, EditorInfo.IME_ACTION_UNSPECIFIED))
        assertEquals(EnterStrategy.EDITOR_ACTION, strat(0x00004001 or InputType.TYPE_TEXT_FLAG_MULTI_LINE, EditorInfo.IME_ACTION_SEND))
        assertEquals(EnterStrategy.KEY_EVENT, strat(0x00004001 or InputType.TYPE_TEXT_FLAG_MULTI_LINE, EditorInfo.IME_ACTION_UNSPECIFIED))
        assertEquals(EnterStrategy.EDITOR_ACTION, strat(0x00000001, EditorInfo.IME_ACTION_SEARCH))
    }

    @Test
    fun `session commit guard and editor readback require exact current session and full unclipped text`() {
        val conn = commitConn()
        ImeBridge.startSession("session-a", "com.tencent.mm", null) { conn }
        assertFalse(ImeBridge.commitIfCurrentSession("wrong", "fixed") { true })
        assertFalse(ImeBridge.commitIfCurrentSession("session-a", "fixed") { false })
        assertTrue(ImeBridge.commitIfCurrentSession("session-a", "fixed") { ImeBridge.focusedInputId == "session-a" })
        assertEquals(1, commits)

        ImeBridge.startSession("session-b", "com.tencent.mm", null) { conn }
        assertFalse(ImeBridge.commitIfCurrentSession("session-a", "fixed") { true })
        ImeBridge.finishSession()
        assertFalse(ImeBridge.commitIfCurrentSession("session-b", "fixed") { true })
        assertEquals(1, commits)

        val expected = "东京三日游"
        val field = ExtractedText().apply { text = expected; startOffset = 0; partialStartOffset = -1; partialEndOffset = -1; selectionStart = expected.length; selectionEnd = expected.length }
        ImeBridge.startSession("search", "com.xingin.xhs", null) { commitConn(field) }
        val sess = requireNotNull(ImeBridge.session())
        assertTrue(ImeBridge.matchesCommittedText(sess, expected))
        field.text = "搜索, $expected"; assertFalse(ImeBridge.matchesCommittedText(sess, expected))
        field.text = expected; field.startOffset = 4; assertFalse(ImeBridge.matchesCommittedText(sess, expected))
        field.startOffset = 0; field.partialEndOffset = expected.length; assertFalse(ImeBridge.matchesCommittedText(sess, expected))
        field.partialEndOffset = -1
        ImeBridge.startSession("clipped", "com.xingin.xhs", null) { commitConn(field, afterCursor = "余") }
        assertFalse(ImeBridge.matchesCommittedText(requireNotNull(ImeBridge.session()), expected))
        assertFalse(ImeBridge.matchesCommittedText(sess, expected)) // 旧会话失效
    }

    @Test
    fun `cursor anchor affine transforms map bounds and markers accurately and reject malformed matrices`() {
        val translated = transformCursorAnchor(
            RawCursorAnchorData(
                AffineMatrix2D.translation(989f, 1780f).values,
                localEditorBounds = FloatRect(51f, 10f, 1511f, 120f),
                insertionMarkerHorizontal = 68f, insertionMarkerTop = 24f, insertionMarkerBaseline = 66f, insertionMarkerBottom = 80f,
                insertionMarkerFlags = ScreenInsertionMarker.FLAG_HAS_VISIBLE_REGION,
                localVisibleLineBounds = listOf(FloatRect(55f, 24f, 400f, 80f)),
            ), 42, CursorUpdateRequestMode.FILTERED_2ARG,
        )!!
        assertEquals(FloatPoint(989f, 1780f), translated.matrixOrigin)
        assertEquals(FloatRect(1040f, 1790f, 2500f, 1900f), translated.editorBounds)
        assertEquals("visible", translated.insertionMarker?.visibility)
        assertEquals(listOf(FloatRect(1044f, 1804f, 1389f, 1860f)), translated.visibleLineBounds)

        val scaled = transformCursorAnchor(
            RawCursorAnchorData(
                AffineMatrix2D.scaleAndTranslate(1.5f, 2f, 100f, 200f).values,
                localEditorBounds = FloatRect(10f, 20f, 110f, 70f),
                insertionMarkerHorizontal = 20f, insertionMarkerTop = 25f, insertionMarkerBaseline = Float.NaN, insertionMarkerBottom = 45f,
                insertionMarkerFlags = ScreenInsertionMarker.FLAG_HAS_VISIBLE_REGION or ScreenInsertionMarker.FLAG_HAS_INVISIBLE_REGION,
            ), 42, CursorUpdateRequestMode.FILTERED_2ARG,
        )!!
        assertEquals(FloatRect(115f, 240f, 265f, 340f), scaled.editorBounds)
        assertNull(scaled.insertionMarker?.baseline)
        assertEquals("partially_visible", scaled.insertionMarker?.visibility)

        val rotated = transformCursorAnchor(
            RawCursorAnchorData(floatArrayOf(0f, -1f, 1000f, 1f, 0f, 500f, 0f, 0f, 1f), localEditorBounds = FloatRect(0f, 0f, 100f, 40f)),
            42, CursorUpdateRequestMode.FILTERED_2ARG,
        )!!
        assertEquals(FloatRect(960f, 500f, 1000f, 600f), rotated.editorBounds)

        for (bad in listOf(
            floatArrayOf(1f, 0f, 100f, 0f, 1f, 100f, 0.001f, 0f, 1f),
            floatArrayOf(1f, 0f, 100f, 0f, 1f, 100f, 0f, 0f, 2f),
            floatArrayOf(0f, 0f, 100f, 0f, 1f, 100f, 0f, 0f, 1f),
            floatArrayOf(1f, 0f, Float.NaN, 0f, 1f, 100f, 0f, 0f, 1f),
        )) assertNull(transformCursorAnchor(RawCursorAnchorData(bad), 42, CursorUpdateRequestMode.FILTERED_2ARG))
        assertNull(transformCursorAnchor(RawCursorAnchorData(AffineMatrix2D.identity().values, hasMatrix = false), 42, CursorUpdateRequestMode.FILTERED_2ARG))

        val invis = transformCursorAnchor(
            RawCursorAnchorData(AffineMatrix2D.translation(500f, 600f).values, insertionMarkerHorizontal = 10f, insertionMarkerTop = 10f, insertionMarkerBottom = 50f, insertionMarkerFlags = ScreenInsertionMarker.FLAG_HAS_INVISIBLE_REGION),
            42, CursorUpdateRequestMode.LEGACY_1ARG,
        )!!
        assertEquals("invisible", invis.insertionMarker?.visibility)
        assertNull(invis.usableInsertionMarker)
        assertFalse(invis.hasPrimaryGeometry)
    }

    @Test
    fun `requestCursorAnchor supports 2-arg filtered, 1-arg fallback, declined release, sensitive rejection, generation churn, and cancel release`() {
        val (c1, calls1) = cursorConn()
        val s1 = startSession(conn = c1)
        val f1 = ImeBridge.requestCursorAnchor(s1, direct, sdkInt = 34)
        assertEquals(listOf(listOf(InputConnection.CURSOR_UPDATE_IMMEDIATE, InputConnection.CURSOR_UPDATE_FILTER_EDITOR_BOUNDS or InputConnection.CURSOR_UPDATE_FILTER_INSERTION_MARKER or InputConnection.CURSOR_UPDATE_FILTER_VISIBLE_LINE_BOUNDS)), calls1)
        ImeBridge.observeCursorAnchorRaw(c1, RawCursorAnchorData(AffineMatrix2D.translation(1000f, 1800f).values, localEditorBounds = FloatRect(0f, 0f, 800f, 100f)))
        assertEquals(FloatRect(1000f, 1800f, 1800f, 1900f), (f1.join() as CursorAnchorProbeResult.Received).geometry?.editorBounds)

        // 2-arg 拒绝回退 1-arg；两者均拒绝返回 Declined 并释放槽位
        val (c2, calls2) = cursorConn(onFiltered = { _, _ -> false }, onLegacy = { true })
        val f2 = ImeBridge.requestCursorAnchor(startSession(conn = c2), direct, sdkInt = 35)
        assertEquals(listOf(InputConnection.CURSOR_UPDATE_IMMEDIATE), calls2[1])
        ImeBridge.observeCursorAnchorRaw(c2, RawCursorAnchorData(AffineMatrix2D.translation(1040f, 1820f).values, insertionMarkerHorizontal = 12f, insertionMarkerTop = 10f, insertionMarkerBaseline = 42f, insertionMarkerBottom = 52f, insertionMarkerFlags = ScreenInsertionMarker.FLAG_HAS_VISIBLE_REGION))
        assertNotNull((f2.join() as CursorAnchorProbeResult.Received).geometry?.usableInsertionMarker)

        val (c3, calls3) = cursorConn(onFiltered = { _, _ -> false }, onLegacy = { false })
        val s3 = startSession(conn = c3)
        repeat(2) { assertEquals(CursorAnchorProbeResult.Declined(false, false), ImeBridge.requestCursorAnchor(s3, direct, sdkInt = 35).join()) }
        assertEquals(4, calls3.size)

        // TYPE_NULL / 密码框零 IC 调用；代次变化/错连接 fail-closed；BUSY 后 cancel 立刻释放槽位
        val (c4, calls4) = cursorConn()
        assertEquals(CursorAnchorProbeResult.Rejected.INPUT_TYPE_NULL, ImeBridge.requestCursorAnchor(startSession("n", inputType = InputType.TYPE_NULL, conn = c4), direct, sdkInt = 35).join())
        assertEquals(CursorAnchorProbeResult.Rejected.SENSITIVE_FIELD, ImeBridge.requestCursorAnchor(startSession("p", inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD, conn = c4), direct, sdkInt = 35).join())
        assertEquals(0, calls4.size)

        val g1 = startSession("same", conn = c4)
        val pending = ImeBridge.requestCursorAnchor(g1, direct, sdkInt = 35)
        val g2 = startSession("same", conn = c4)
        assertTrue(g2.generation > g1.generation && pending.join() == CursorAnchorProbeResult.Rejected.CONTEXT_CHANGED)

        val (otherConn, _) = cursorConn()
        val wrongLive = ImeBridge.requestCursorAnchor(g2, direct, sdkInt = 35)
        ImeBridge.observeCursorAnchorRaw(otherConn, RawCursorAnchorData(AffineMatrix2D.translation(10f, 10f).values))
        assertEquals(CursorAnchorProbeResult.Rejected.CONTEXT_CHANGED, wrongLive.join())

        val active = ImeBridge.requestCursorAnchor(g2, direct, sdkInt = 35)
        assertEquals(CursorAnchorProbeResult.Rejected.BUSY, ImeBridge.requestCursorAnchor(g2, direct, sdkInt = 35).join())
        active.cancel(false)
        val fresh = ImeBridge.requestCursorAnchor(g2, direct, sdkInt = 35)
        ImeBridge.observeCursorAnchorRaw(c4, RawCursorAnchorData(AffineMatrix2D.translation(1040f, 1800f).values, localEditorBounds = FloatRect(0f, 0f, 400f, 100f)))
        assertEquals(FloatRect(1040f, 1800f, 1440f, 1900f), (fresh.join() as CursorAnchorProbeResult.Received).geometry?.editorBounds)
    }
}
