package dev.magina.gateway.overlay

import android.content.Intent
import android.view.Gravity
import android.view.WindowManager
import androidx.core.content.ContextCompat
import dev.magina.gateway.core.SafetyFallbacks
import dev.magina.gateway.overlay.ConfirmOverlayVisibilityController.Action
import dev.magina.gateway.overlay.ConfirmOverlayVisibilityController.Phase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ConfirmOverlayTest {
    private val unlocked = ConfirmOverlayDeviceState(false, false, true)
    private val keyguardOnly = ConfirmOverlayDeviceState(true, false, true)
    private val locked = ConfirmOverlayDeviceState(true, true, true)
    private val screenOff = ConfirmOverlayDeviceState(false, false, false)

    private fun armedController(): ConfirmOverlayVisibilityController = ConfirmOverlayVisibilityController().apply {
        val g = (beginInitialAttach(unlocked) as Action.AttachInitial).generation
        assertTrue(registerFrameCommit(g))
        assertEquals(Action.NoOp, observeDraw(g))
        assertEquals(Action.InitialFrameCommitted(g), observeFrameCommitted(g))
        assertEquals(Action.EnableButtons(g), onEvidenceReady())
    }

    @Test
    fun `device state and broadcast allowlist enforce fail-closed hiding and deferred reattach on screen on`() {
        assertFalse(resolveConfirmOverlayDeviceState(false, false, true).shouldHideOverlay)
        for (st in listOf(
            resolveConfirmOverlayDeviceState(true, false, true),
            resolveConfirmOverlayDeviceState(false, true, true),
            resolveConfirmOverlayDeviceState(false, false, false),
            resolveConfirmOverlayDeviceState(null, false, true),
            resolveConfirmOverlayDeviceState(false, null, true),
            resolveConfirmOverlayDeviceState(false, false, null),
            resolveConfirmOverlayDeviceState(false, false, true, Intent.ACTION_SCREEN_OFF),
            resolveConfirmOverlayDeviceState(true, true, true, Intent.ACTION_SCREEN_ON),
            resolveConfirmOverlayDeviceState(true, false, true, Intent.ACTION_USER_PRESENT),
        )) assertTrue(st.shouldHideOverlay)
        assertFalse(resolveConfirmOverlayDeviceState(false, false, true, Intent.ACTION_SCREEN_ON).shouldHideOverlay)
        assertFalse(resolveConfirmOverlayDeviceState(false, false, true, Intent.ACTION_USER_PRESENT).shouldHideOverlay)

        assertTrue(isConfirmOverlayLockBroadcastAction(Intent.ACTION_SCREEN_OFF) && isConfirmOverlayLockBroadcastAction(Intent.ACTION_SCREEN_ON) && isConfirmOverlayLockBroadcastAction(Intent.ACTION_USER_PRESENT))
        assertFalse(isConfirmOverlayLockBroadcastAction(null) || isConfirmOverlayLockBroadcastAction("") || isConfirmOverlayLockBroadcastAction("dev.magina.gateway.FAKE_UNLOCK"))
        assertFalse(shouldAllowOverlayReattachOnBroadcast(Intent.ACTION_SCREEN_OFF) || shouldAllowOverlayReattachOnBroadcast(Intent.ACTION_SCREEN_ON))
        assertTrue(shouldAllowOverlayReattachOnBroadcast(Intent.ACTION_USER_PRESENT) && shouldAllowOverlayReattachOnBroadcast(null))
        assertTrue(SafetyFallbacks.OVERLAY_LOCKED.startsWith(SafetyFallbacks.TERMINAL) && SafetyFallbacks.OVERLAY_LOCKED.contains("不得输出 [AWAIT_CONFIRM]"))
    }

    @Test
    fun `visibility controller enforces initial frame fence, lock hide, unlock reattach ordering, generation isolation, and close`() {
        // 锁屏初始挂载直接闭环失败
        for (st in listOf(keyguardOnly, locked, screenOff)) {
            val c = ConfirmOverlayVisibilityController()
            assertEquals(Action.FailLockedBeforeShown, c.beginInitialAttach(st))
            assertEquals(Phase.CLOSED, c.phase())
            assertFalse(c.canAcceptOverlayDecision(c.currentGeneration(), unlocked))
        }

        // 首帧未提交即锁屏 -> DetachAndFailLocked + 忽略迟到帧回调
        val abortCtrl = ConfirmOverlayVisibilityController()
        val g0 = (abortCtrl.beginInitialAttach(unlocked) as Action.AttachInitial).generation
        assertTrue(abortCtrl.registerFrameCommit(g0))
        assertEquals(Action.DetachAndFailLocked(g0), abortCtrl.onDeviceStateChanged(locked))
        assertEquals(Phase.CLOSED, abortCtrl.phase())
        assertEquals(Action.NoOp, abortCtrl.observeFrameCommitted(g0))

        // 首帧支持 commit-before-draw；证据未就绪时不启用按钮；锁屏隐藏、解锁需新 draw+commit 围栏
        val c1 = ConfirmOverlayVisibilityController()
        val g1 = (c1.beginInitialAttach(unlocked) as Action.AttachInitial).generation
        assertTrue(c1.registerFrameCommit(g1))
        assertEquals(Action.NoOp, c1.observeFrameCommitted(g1))
        assertEquals(Action.InitialFrameCommitted(g1), c1.observeDraw(g1))
        assertEquals(Phase.EVIDENCE_PENDING, c1.phase())
        // 取证阶段锁屏再解锁：未 evidenceReady 前即使新帧提交也不能启用按钮
        assertEquals(Action.DetachForLock(g1), c1.onDeviceStateChanged(locked))
        val g2 = (c1.onDeviceStateChanged(unlocked) as Action.ReattachAfterUnlock).generation
        assertTrue(g2 > g1 && c1.registerFrameCommit(g2))
        assertEquals(Action.NoOp, c1.observeDraw(g2))
        assertEquals(Action.NoOp, c1.observeFrameCommitted(g2))
        assertFalse(c1.canAcceptOverlayDecision(g2, unlocked))
        assertEquals(Action.EnableButtons(g2), c1.onEvidenceReady())
        assertTrue(c1.canAcceptOverlayDecision(g2, unlocked))

        // 取证先于重挂帧提交时，仍需等帧提交才启用；多次锁屏/解锁代次隔离；ACTION_SCREEN_ON 延迟重挂
        val c2 = armedController()
        val seen = mutableListOf(c2.currentGeneration())
        repeat(2) {
            val prev = c2.currentGeneration()
            assertEquals(Action.DetachForLock(prev), c2.onDeviceStateChanged(locked, allowReattach = false))
            assertEquals(Action.NoOp, c2.onDeviceStateChanged(unlocked, allowReattach = false)) // 避免 OEM 锁屏闪烁
            val re = c2.onDeviceStateChanged(unlocked, allowReattach = true) as Action.ReattachAfterUnlock
            assertTrue(c2.registerFrameCommit(re.generation))
            assertEquals(Action.NoOp, c2.observeFrameCommitted(re.generation))
            assertEquals(Action.EnableButtons(re.generation), c2.observeDraw(re.generation))
            seen.forEach { assertFalse(c2.canAcceptOverlayDecision(it, unlocked)) }
            assertTrue(c2.canAcceptOverlayDecision(re.generation, unlocked))
            seen.add(re.generation)
        }
        // 实时点击门禁与 close 终态
        val curG = c2.currentGeneration()
        assertFalse(c2.canAcceptOverlayDecision(curG, keyguardOnly) || c2.canAcceptOverlayDecision(curG, screenOff) || c2.canAcceptOverlayDecision(curG + 1, unlocked))
        assertTrue(c2.close())
        assertFalse(c2.close())
        assertEquals(Action.NoOp, c2.onDeviceStateChanged(unlocked))
        assertFalse(c2.canAcceptOverlayDecision(curG, unlocked))
    }

    @Test
    fun `window policy pins timeout, host priority, bottom-center tablet or phone layout, overflow safety, and receiver flags`() {
        assertEquals(ConfirmOverlayWindowKind.ACCESSIBILITY_OVERLAY, chooseConfirmOverlayWindowKind(true, false))
        assertEquals(ConfirmOverlayWindowKind.ACCESSIBILITY_OVERLAY, chooseConfirmOverlayWindowKind(true, true))
        assertEquals(ConfirmOverlayWindowKind.APPLICATION_OVERLAY, chooseConfirmOverlayWindowKind(false, true))
        assertEquals(ConfirmOverlayWindowKind.UNAVAILABLE, chooseConfirmOverlayWindowKind(false, false))
        assertEquals(90_000L, ConfirmOverlay.DEFAULT_CONFIRM_TIMEOUT_MS)
        assertEquals(ContextCompat.RECEIVER_EXPORTED, CONFIRM_OVERLAY_LOCK_RECEIVER_FLAGS)

        val tabletLand = confirmOverlayWindowLayout(2800, 1968, 2.5f)
        assertEquals(Gravity.BOTTOM, tabletLand.gravity and Gravity.VERTICAL_GRAVITY_MASK)
        assertNotEquals(Gravity.TOP, tabletLand.gravity and Gravity.VERTICAL_GRAVITY_MASK)
        assertEquals(Gravity.CENTER_HORIZONTAL, tabletLand.gravity and Gravity.HORIZONTAL_GRAVITY_MASK)
        assertEquals(1800, tabletLand.width)
        assertEquals(30, tabletLand.yOffsetPx)
        assertEquals(704, tabletLand.maxBodyHeightPx)
        assertTrue(tabletLand.fitSystemBarsAndCutout && !tabletLand.fitIme)
        assertTrue(tabletLand.flags and WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE != 0)
        assertTrue(tabletLand.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL != 0)
        assertEquals(0, tabletLand.flags and (WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS or WindowManager.LayoutParams.FLAG_SECURE))

        assertEquals(1800 to 1120, confirmOverlayWindowLayout(1968, 2800, 2.5f).let { it.width to it.maxBodyHeightPx })
        assertEquals(WindowManager.LayoutParams.MATCH_PARENT to 1080, confirmOverlayWindowLayout(1260, 2800, 3.0f).let { it.width to it.maxBodyHeightPx })
        assertEquals(2160 to 240, confirmOverlayWindowLayout(2400, 1080, 3.0f).let { it.width to it.maxBodyHeightPx })

        val threshold = (CONFIRM_OVERLAY_MAX_WIDTH_DP + CONFIRM_OVERLAY_HORIZONTAL_MARGIN_DP * 2) * 2
        assertEquals(WindowManager.LayoutParams.MATCH_PARENT, confirmOverlayWindowLayout(threshold, density = 2.0f).width)
        assertEquals(CONFIRM_OVERLAY_MAX_WIDTH_DP * 2, confirmOverlayWindowLayout(threshold + 1, density = 2.0f).width)

        for ((w, h, d) in listOf(Triple(0, 0, 2.5f), Triple(-100, -200, 2.5f), Triple(2800, 1968, 0f), Triple(2800, 1968, Float.NaN), Triple(1000, 1000, Float.MAX_VALUE))) {
            val l = confirmOverlayWindowLayout(w, h, d)
            assertEquals(WindowManager.LayoutParams.MATCH_PARENT, l.width)
            assertTrue(l.yOffsetPx > 0 && !l.fitIme)
            if (h <= 0) assertNull(l.maxBodyHeightPx) else assertNotNull(l.maxBodyHeightPx)
        }
        assertEquals(100, confirmOverlayWindowLayout(800, 300, 2.5f).maxBodyHeightPx)
    }

    @Test
    fun `confirm card capture checks left margin band with tolerance, clamps overflow, and rejects missing or degenerate cards`() {
        val cardColor = 0xF2222222.toInt()
        val target = ConfirmCardTarget(0, 0, 1260, 620, cardColor)
        fun vis(px: (Int, Int) -> Int) = confirmCardVisibleInCapture(target, 1260, 2800, px)

        assertTrue(vis { _, _ -> cardColor })
        assertTrue(vis { _, _ -> 0xFF2E2E2E.toInt() }) // alpha blend tolerance
        assertTrue(vis { x, _ -> if (x >= 48) 0xFFFFFFFF.toInt() else cardColor })
        assertFalse(vis { _, _ -> 0xFFEDEDED.toInt() })
        assertFalse(vis { _, y -> if (y < 60) cardColor else 0xFFEDEDED.toInt() })
        assertFalse(confirmCardVisibleInCapture(target.copy(right = 12, bottom = 12), 1260, 2800, pixelAt = { _, _ -> cardColor }))
        assertTrue(confirmCardVisibleInCapture(target.copy(right = 5000, bottom = 5000), 1260, 2800, pixelAt = { x, y ->
            if (x < 1260 && y < 2800) cardColor else throw AssertionError("越界 $x,$y")
        }))

        val tablet = ConfirmCardTarget(500, 1080, 2300, 1880, cardColor)
        assertTrue(confirmCardVisibleInCapture(tablet, 2800, 1968, pixelAt = { x, y -> if (x in 500 until 2300 && y in 1080 until 1880) cardColor else 0xFFEDEDED.toInt() }))
        assertFalse(confirmCardVisibleInCapture(tablet, 2800, 1968, pixelAt = { _, y -> if (y < 700) cardColor else 0xFFEDEDED.toInt() }))
    }
}
