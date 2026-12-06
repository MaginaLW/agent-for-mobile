package dev.magina.gateway.core

import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class SafetyEvidenceTest {
    private val imeSessionId = "ime|0123456789abcdef01234567"
    private val nodeId = "7|com.tencent.mm:id/chat_input|android.widget.EditText|com.tencent.mm|10,20,100,80"
    private val strict = FocusIdentity(IdentitySource.A11Y, nodeId, imeSessionId)
    private val degraded = FocusIdentity(IdentitySource.IME_ONLY, null, imeSessionId)
    private val bounds = "[10,20][100,80]"

    @Test
    fun `focus identity enforces source invariants, cursor anchor windowId, and bounds consistency`() {
        assertEquals(IdentitySource.A11Y, FocusIdentity.of(nodeId, imeSessionId)?.source)
        assertFalse(FocusIdentity.of(nodeId, imeSessionId)!!.degraded)
        for (absent in listOf(null, "", "   ")) {
            val id = FocusIdentity.of(absent, imeSessionId)
            assertEquals(IdentitySource.IME_ONLY, id?.source)
            assertTrue(id!!.degraded)
        }
        for ((a, i) in listOf(imeSessionId to imeSessionId, "chat-input" to imeSessionId, nodeId to null, nodeId to "ime|not-hex", null to null, "" to "")) {
            assertNull(FocusIdentity.of(a, i))
        }
        val anchor = FocusIdentity.ofCursorAnchor(20, imeSessionId)!!
        assertEquals(IdentitySource.IME_CURSOR_ANCHOR, anchor.source)
        assertTrue(anchor.degraded && anchor.describe().contains("source=ime_cursor_anchor") && anchor.describe().contains(",win=20"))
        assertEquals(0, FocusIdentity.ofCursorAnchor(0, imeSessionId)?.cursorAnchorWindowId)
        assertNull(FocusIdentity.ofCursorAnchor(-1, imeSessionId))
        assertNull(FocusIdentity.ofCursorAnchor(20, "ime|not-hex"))

        listOf(
            { FocusIdentity(IdentitySource.A11Y, null, imeSessionId) },
            { FocusIdentity(IdentitySource.A11Y, nodeId, imeSessionId, cursorAnchorWindowId = 20) },
            { FocusIdentity(IdentitySource.IME_ONLY, nodeId, imeSessionId) },
            { FocusIdentity(IdentitySource.IME_ONLY, null, imeSessionId, cursorAnchorWindowId = 20) },
            { FocusIdentity(IdentitySource.IME_CURSOR_ANCHOR, null, imeSessionId, cursorAnchorWindowId = null) },
            { FocusIdentity(IdentitySource.IME_CURSOR_ANCHOR, null, imeSessionId, cursorAnchorWindowId = -1) },
            { FocusIdentity(IdentitySource.IME_CURSOR_ANCHOR, nodeId, imeSessionId, cursorAnchorWindowId = 20) },
        ).forEach { assertTrue(runCatching(it).exceptionOrNull() is IllegalArgumentException) }

        assertTrue(FocusIdentity.boundsConsistent(IdentitySource.A11Y, bounds))
        assertFalse(FocusIdentity.boundsConsistent(IdentitySource.A11Y, null) || FocusIdentity.boundsConsistent(IdentitySource.A11Y, ""))
        assertTrue(FocusIdentity.boundsConsistent(IdentitySource.IME_CURSOR_ANCHOR, "[1048,1834][2578,1946]"))
        assertFalse(FocusIdentity.boundsConsistent(IdentitySource.IME_CURSOR_ANCHOR, null) || FocusIdentity.boundsConsistent(IdentitySource.IME_CURSOR_ANCHOR, "  "))
        assertTrue(FocusIdentity.boundsConsistent(IdentitySource.IME_ONLY, null))
        assertFalse(FocusIdentity.boundsConsistent(IdentitySource.IME_ONLY, bounds) || FocusIdentity.boundsConsistent(IdentitySource.IME_ONLY, ""))
    }

    @Test
    fun `input commit evidence enforces preview truncation, ttl, readable text check, strict vs degraded isolation, and rebuild reinstall`() {
        var now = 1_000L
        val store = InputCommitEvidenceStore(ttlMs = 500L, clock = { now })
        val longText = "这是需要由真人确认的实际输入内容".repeat(8)
        val ev = store.record(longText, strict, readbackVerified = true)
        assertEquals(longText.length, ev.length)
        assertEquals(InputCommitEvidence.sha256(longText), ev.sha256)
        assertFalse(ev.preview == longText || ev.toString().contains(longText))

        val shortEv = store.record("原始输入", strict, readbackVerified = true)
        assertEquals(TextNorm.ocr("原始输入"), shortEv.ocrBaseline?.normalized)
        assertEquals(shortEv, store.current(strict, "原始输入"))
        assertEquals(shortEv, store.current(strict, null))
        assertNull(store.current(strict, "外部改写"))
        assertNull(store.current(degraded)) // 严格链与降级链隔离
        assertFalse(shortEv.copy(preview = "伪造").matchesReadableText("原始输入"))

        val second = store.record("原始输入", strict, readbackVerified = true)
        assertTrue(second.commitId != shortEv.commitId)
        now = 1_500L
        assertNull(store.current(strict))

        val rebuilt = EvidenceRebuild.Rebuilt("com.tencent.mm", "文件传输助手", shortEv.sha256, shortEv.length)
        val installed = store.installRebuilt(rebuilt, shortEv.preview, shortEv.ocrBaseline, strict, readbackVerified = true)
        assertEquals(2_000L, installed.expiresAtMs)
        assertEquals(installed, store.current(strict))

        store.record("未读回", degraded, readbackVerified = false)
        assertNull(store.current(strict))
        assertFalse(store.current(degraded)!!.readbackVerified)
    }

    @Test
    fun `prepared target evidence enforces mismatch fail-closed, degraded bounds consistency, and explicit ref guard`() {
        var now = 1_000L
        val store = PreparedTargetEvidenceStore(ttlMs = 500L, clock = { now })
        val first = store.record("文件传输助手", "com.tencent.mm", strict, bounds)
        val moved = FocusIdentity(IdentitySource.A11Y, nodeId.replace("|10,", "|11,"), imeSessionId)
        val second = store.record("文件传输助手", "com.tencent.mm", moved, bounds)
        assertTrue(second.preparedId > first.preparedId)
        assertEquals(second, store.current("com.tencent.mm", moved, bounds))
        assertNull(store.current("com.tencent.mm", strict, bounds))

        // 包、焦点、几何、会话、TTL 任一错配均失败并清空
        listOf(
            { store.current("other.pkg", strict, bounds) },
            { store.current("com.tencent.mm", FocusIdentity(IdentitySource.A11Y, nodeId.replace("chat_input", "search"), imeSessionId), bounds) },
            { store.current("com.tencent.mm", strict, "[0,0][1,1]") },
            { store.current("com.tencent.mm", FocusIdentity(IdentitySource.A11Y, nodeId, "ime|fedcba9876543210fedcba98"), bounds) },
            { store.current("com.tencent.mm", degraded, null) },
        ).forEach { check ->
            store.record("文件传输助手", "com.tencent.mm", strict, bounds)
            assertNull(check())
            assertNull(store.current("com.tencent.mm", strict, bounds))
        }
        store.record("文件传输助手", "com.tencent.mm", strict, bounds)
        now += 500
        assertNull(store.current("com.tencent.mm", strict, bounds))

        val degRec = store.record("文件传输助手", "com.tencent.mm", degraded, null)
        assertEquals(degRec, store.current("com.tencent.mm", degraded, null))
        assertNull(store.current("com.tencent.mm", degraded, bounds))
        assertTrue(runCatching { store.record("t", "com.tencent.mm", strict, null) }.exceptionOrNull() is IllegalArgumentException)
        assertTrue(runCatching { store.record("t", "com.tencent.mm", degraded, bounds) }.exceptionOrNull() is IllegalArgumentException)

        // preparedTarget 存在时任何显式 ref 均 E_BLOCKED 且清空双库；不存在时保留旧行为
        val prepared = PreparedTargetEvidenceStore(500L) { now }.apply { record("文件传输助手", "com.tencent.mm", strict, bounds) }
        val input = InputCommitEvidenceStore().apply { record("待发送", strict, readbackVerified = true) }
        try {
            guardPreparedTargetTypeTextArgs(JSONObject().put("text", "x").put("ref", "e1"), prepared, input)
            fail("prepared target + ref 必须 fail-closed")
        } catch (e: GatewayError) {
            assertEquals(ErrorCode.E_BLOCKED, e.code)
        }
        assertNull(prepared.peekActive())
        assertNull(input.current(strict))
        guardPreparedTargetTypeTextArgs(JSONObject().put("text", "x").put("ref", "legacy"), prepared, input)
    }

    @Test
    fun `send verdict policy enforces three-state a11y and OCR boundaries including blank and over 64 char`() {
        fun ev(text: String) = InputCommitEvidence(1, InputCommitEvidence.preview(text), text.length, InputCommitEvidence.sha256(text), strict, true, 0, Long.MAX_VALUE)

        assertEquals(SendVerification.SENT, SendVerdictPolicy.fromAccessibilityText(ev("你好世界"), "").state)
        assertEquals(SendVerification.NOT_SENT, SendVerdictPolicy.fromAccessibilityText(ev("你好世界"), "你好世界").state)
        assertEquals(SendVerification.UNVERIFIED, SendVerdictPolicy.fromAccessibilityText(ev("你好世界"), "换了别的字").state)
        assertEquals(SendVerification.UNVERIFIED, SendVerdictPolicy.fromAccessibilityText(null, "").state)
        assertEquals(SendVerification.UNVERIFIED, SendVerdictPolicy.fromOcrReadback(null, "任何") { it }.state)

        assertEquals(SendVerification.NOT_SENT, SendVerdictPolicy.fromOcrReadback(ev("P0ALLOW-ABCDEF"), "噪声 P0ALLOW-ABCDEF 噪声") { it }.state)
        assertEquals(SendVerification.SENT, SendVerdictPolicy.fromOcrReadback(ev("P0ALLOW-ABCDEF"), "说点什么...") { it }.state)
        for (blank in listOf(null, "", "   ")) {
            assertEquals(SendVerification.UNVERIFIED, SendVerdictPolicy.fromOcrReadback(ev("P0ALLOW-ABCDEF"), blank) { it }.state)
        }
        val overLimit = "长".repeat(InputCommitEvidence.PREVIEW_LIMIT + 1)
        assertEquals(SendVerification.UNVERIFIED, SendVerdictPolicy.fromOcrReadback(ev(overLimit), "说点什么...") { it }.state)
        assertEquals(SendVerification.SENT, SendVerdictPolicy.fromAccessibilityText(ev(overLimit), "").state)
        assertEquals(SendVerification.SENT, SendVerdictPolicy.fromOcrReadback(ev("长".repeat(InputCommitEvidence.PREVIEW_LIMIT)), "说点什么...") { it }.state)
        assertEquals(SendVerification.UNVERIFIED, SendVerdictPolicy.fromOcrReadback(ev("ab"), "说点什么...") { it }.state)
        assertEquals(SendVerification.NOT_SENT, SendVerdictPolicy.fromOcrReadback(ev("p0allow-abcdef"), ") P0ALLOW - ABCDEF (") { it.replace(" ", "").uppercase() }.state)
    }

    @Test
    fun `mutation coordinator serializes writes, enforces invalidation matrix, and blocks concurrent mutators`() {
        assertTrue(shouldSerializeUiCall(Level.W, "press_key", false) && shouldSerializeUiCall(Level.D, "d", false) && shouldSerializeUiCall(Level.R, "ui_find", true))
        assertFalse(shouldSerializeUiCall(Level.R, "ui_snapshot", false) || shouldSerializeUiCall(Level.R, "ui_find", false))

        val inputStore = InputCommitEvidenceStore()
        for (action in listOf("click", "long_click", "dismiss", "scroll", "set_text")) {
            inputStore.record("x", strict, true)
            assertTrue(invalidateInputEvidenceForMutation(inputStore, Level.W, "ui_action", action = action))
            assertNull(inputStore.current(strict))
        }
        inputStore.record("x", strict, true)
        assertTrue(invalidateInputEvidenceForMutation(inputStore, Level.W, "type_text"))
        inputStore.record("x", strict, true)
        assertTrue(invalidateInputEvidenceForMutation(inputStore, Level.R, "ui_find", scrollSearch = true))
        val keepEnter = inputStore.record("x", strict, true)
        assertFalse(invalidateInputEvidenceForMutation(inputStore, Level.W, "press_key", key = "enter"))
        assertFalse(invalidateInputEvidenceForMutation(inputStore, Level.R, "ui_snapshot"))
        assertFalse(invalidateInputEvidenceForMutation(inputStore, Level.W, "ui_action", action = "click", isRetractableSendAction = true))
        assertEquals(keepEnter, inputStore.current(strict))

        val prepStore = PreparedTargetEvidenceStore()
        val keepPrep = prepStore.record("文件传输助手", "com.tencent.mm", strict, bounds)
        assertFalse(invalidatePreparedTargetForMutation(prepStore, Level.W, "type_text"))
        assertFalse(invalidatePreparedTargetForMutation(prepStore, Level.W, "press_key", key = "enter"))
        assertFalse(invalidatePreparedTargetForMutation(prepStore, Level.W, "ui_action", action = "click", isRetractableSendAction = true))
        assertEquals(keepPrep, prepStore.current("com.tencent.mm", strict, bounds))
        for ((lvl, tool, key, scroll) in listOf(
            listOf(Level.W, "macro_run", null, false),
            listOf(Level.W, "ui_action", null, false),
            listOf(Level.W, "press_key", "back", false),
            listOf(Level.D, "future_danger", null, false),
            listOf(Level.R, "ui_find", null, true),
        )) {
            prepStore.record("文件传输助手", "com.tencent.mm", strict, bounds)
            assertTrue(invalidatePreparedTargetForMutation(prepStore, lvl as Level, tool as String, key as String?, scrollSearch = scroll as Boolean))
            assertNull(prepStore.current("com.tencent.mm", strict, bounds))
        }

        val before = PreparedTargetEvidence(1, "文件传输助手", "com.tencent.mm", strict, bounds, 1, 2)
        val committed = InputCommitEvidence(1, "x", 1, InputCommitEvidence.sha256("x"), strict, true, 1, 2)
        assertTrue(preparedTargetSurvivesTypeText(before, before.copy(), committed, succeeded = true))
        assertFalse(preparedTargetSurvivesTypeText(before, null, committed, succeeded = true))
        assertFalse(preparedTargetSurvivesTypeText(before, before, committed.copy(identity = degraded), succeeded = true))
        assertFalse(preparedTargetSurvivesTypeText(before, before, committed, succeeded = false))

        // 并发串行：第一个 mutator 持有锁时第二个不得进入
        val coordinator = UiMutationCoordinator()
        val firstEntered = CountDownLatch(1)
        val allowFinish = CountDownLatch(1)
        val secondEntered = CountDownLatch(1)
        val order = Collections.synchronizedList(mutableListOf<String>())
        val pool = Executors.newFixedThreadPool(2)
        try {
            val f1 = pool.submit { coordinator.runExclusive { order += "1-in"; firstEntered.countDown(); assertTrue(allowFinish.await(2, TimeUnit.SECONDS)); order += "1-out" } }
            assertTrue(firstEntered.await(1, TimeUnit.SECONDS))
            val f2 = pool.submit { coordinator.runExclusive { order += "2-in"; secondEntered.countDown() } }
            assertFalse(secondEntered.await(150, TimeUnit.MILLISECONDS))
            allowFinish.countDown()
            f1.get(2, TimeUnit.SECONDS)
            f2.get(2, TimeUnit.SECONDS)
            assertEquals(listOf("1-in", "1-out", "2-in"), order)
        } finally {
            allowFinish.countDown()
            pool.shutdownNow()
        }
    }
}
