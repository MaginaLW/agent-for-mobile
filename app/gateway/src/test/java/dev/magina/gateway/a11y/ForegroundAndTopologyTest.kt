package dev.magina.gateway.a11y

import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** 前台窗口身份追踪、多窗拓扑分类/瞬态重读/窗格分配及自有窗口过滤单测。 */
class ForegroundAndTopologyTest {
    private val wechat = ForegroundWindow(11, ForegroundWindowType.APPLICATION, isActive = true, isFocused = true)
    private val wechatId = ForegroundIdentity.Known(wechat.id, "com.tencent.mm", "com.tencent.mm.ui.LauncherUI")

    private fun trackerAtWeChat(windows: List<ForegroundWindow> = listOf(wechat)) = ForegroundWindowTracker().apply {
        onWindowStateChanged(wechat.id, "com.tencent.mm", "com.tencent.mm.ui.LauncherUI", windows)
    }

    @Test
    fun `tracker accepts active or focused app, ignores overlay IME inactive, and clears missing activity`() {
        val overlay = ForegroundWindow(22, ForegroundWindowType.OTHER)
        val t = trackerAtWeChat(listOf(wechat, overlay))
        assertFalse(t.onWindowStateChanged(overlay.id, "dev.magina.gateway", "android.widget.FrameLayout", listOf(wechat, overlay)))
        assertEquals(wechatId, t.current())

        val settings = ForegroundWindow(33, ForegroundWindowType.APPLICATION, isActive = true, isFocused = true)
        assertTrue(t.onWindowStateChanged(settings.id, "com.android.settings", "com.android.settings.Settings", listOf(wechat.copy(isActive = false, isFocused = false), settings)))
        assertEquals(ForegroundIdentity.Known(33, "com.android.settings", "com.android.settings.Settings"), t.current())

        // 缺少 activity 清空旧值
        val s2 = ForegroundWindow(77, ForegroundWindowType.APPLICATION, isActive = true)
        assertTrue(t.onWindowStateChanged(s2.id, "com.android.settings", null, listOf(s2)))
        assertEquals(ForegroundIdentity.Known(77, "com.android.settings", ""), t.current())

        // IME 与非活动应用事件被忽略
        listOf(
            ForegroundWindow(44, ForegroundWindowType.INPUT_METHOD, isFocused = true),
            ForegroundWindow(55, ForegroundWindowType.APPLICATION),
        ).forEach { ig ->
            val t2 = trackerAtWeChat(listOf(wechat, ig))
            assertFalse(t2.onWindowStateChanged(ig.id, "ignored.pkg", "ignored.Act", listOf(wechat, ig)))
            assertEquals(wechatId, t2.current())
        }

        // 无 active 时回退 focused；同时存在时 active 优先于 focused
        val focusedOnly = ForegroundWindow(66, ForegroundWindowType.APPLICATION, isFocused = true)
        val t3 = ForegroundWindowTracker()
        assertEquals(ForegroundIdentity.Unknown, t3.current())
        assertTrue(t3.onWindowStateChanged(focusedOnly.id, "com.example.f", "com.example.f.Main", listOf(focusedOnly)))
        assertEquals(ForegroundIdentity.Known(66, "com.example.f", "com.example.f.Main"), t3.current())

        val t4 = ForegroundWindowTracker()
        val fWin = wechat.copy(isActive = false, isFocused = true)
        val aWin = ForegroundWindow(111, ForegroundWindowType.APPLICATION, isActive = true)
        assertFalse(t4.onWindowStateChanged(fWin.id, "com.tencent.mm", "L", listOf(fWin, aWin)))
        assertTrue(t4.onWindowStateChanged(aWin.id, "com.android.settings", "S", listOf(fWin, aWin)))
        assertEquals(ForegroundIdentity.Known(111, "com.android.settings", "S"), t4.current())
    }

    @Test
    fun `pending candidate publishes on windows change and resists non-app or reused window ids`() {
        val t = ForegroundWindowTracker()
        val overlay = ForegroundWindow(177, ForegroundWindowType.OTHER, isActive = true, isFocused = true)
        val ime = ForegroundWindow(188, ForegroundWindowType.INPUT_METHOD, isActive = true, isFocused = true)
        val focusedWeChat = wechat.copy(isActive = false, isFocused = true)

        assertFalse(t.onWindowStateChanged(wechat.id, "com.tencent.mm", "com.tencent.mm.ui.LauncherUI", emptyList()))
        assertFalse(t.onWindowStateChanged(199, null, "missing.Package", emptyList()))
        assertFalse(t.onWindowStateChanged(overlay.id, "dev.magina.gateway", "FrameLayout", listOf(overlay, focusedWeChat)))
        assertFalse(t.onWindowStateChanged(ime.id, "dev.magina.gateway.ime", "IMS", listOf(ime, focusedWeChat)))
        assertFalse(t.onWindowStateChanged(overlay.id, "dev.magina.gateway", "FrameLayout", emptyList()))
        assertFalse(t.onWindowStateChanged(ime.id, "dev.magina.gateway.ime", "IMS", emptyList()))
        assertTrue(t.onWindowsChanged(listOf(wechat, overlay, ime)))
        assertEquals(wechatId, t.current())
        listOf(overlay, ime).forEach { stale ->
            assertFalse(t.onWindowsChanged(listOf(stale.copy(type = ForegroundWindowType.APPLICATION))))
            assertEquals(wechatId, t.current())
        }

        // 已知非应用/非活动窗口与延后出现的非应用窗口永不借 id 复用发布
        listOf(
            ForegroundWindow(88, ForegroundWindowType.OTHER, isActive = true, isFocused = true),
            ForegroundWindow(99, ForegroundWindowType.INPUT_METHOD, isActive = true, isFocused = true),
            ForegroundWindow(122, ForegroundWindowType.APPLICATION),
        ).forEach { w ->
            val tKnown = trackerAtWeChat(listOf(wechat))
            assertFalse(tKnown.onWindowStateChanged(w.id, "ign", "Act", listOf(wechat.copy(isActive = false, isFocused = true), w)))
            assertFalse(tKnown.onWindowsChanged(listOf(w.copy(type = ForegroundWindowType.APPLICATION, isActive = true))))
            assertEquals(wechatId, tKnown.current())

            val tPending = ForegroundWindowTracker()
            assertFalse(tPending.onWindowStateChanged(w.id, "stale", "Act", emptyList()))
            assertFalse(tPending.onWindowStateChanged(w.id, "stale", "Act", listOf(w)))
            assertFalse(tPending.onWindowsChanged(listOf(w.copy(type = ForegroundWindowType.APPLICATION, isActive = true, isFocused = true))))
            assertEquals(ForegroundIdentity.Unknown, tPending.current())
        }

        // 缺失包名只删同 id 候选，不影响真实应用候选
        val tMissing = ForegroundWindowTracker()
        tMissing.onWindowStateChanged(wechat.id, "com.tencent.mm", "com.tencent.mm.ui.LauncherUI", emptyList())
        tMissing.onWindowStateChanged(255, "stale", "Act", emptyList())
        assertFalse(tMissing.onWindowStateChanged(255, null, null, emptyList()))
        assertTrue(tMissing.onWindowsChanged(listOf(wechat)))
        assertEquals(wechatId, tMissing.current())
        assertFalse(tMissing.onWindowsChanged(listOf(ForegroundWindow(255, ForegroundWindowType.APPLICATION, isActive = true))))
    }

    @Test
    fun `resolveForeground, recent events ring, cold bootstrap, and same-package switch preserve invariants`() {
        assertEquals(ResolvedForeground(false, "com.android.settings", "", ForegroundUnknownReason.WINDOW_ID_MISMATCH), resolveForeground(wechatId, 155, "com.android.settings"))
        assertEquals(ResolvedForeground(false, "", "", ForegroundUnknownReason.IDENTITY_UNSET), resolveForeground(ForegroundIdentity.Unknown, 166, null))
        assertEquals(ForegroundUnknownReason.NO_APPLICATION_WINDOW, resolveForeground(wechatId, null, null).reason)
        assertEquals(ForegroundUnknownReason.NO_APPLICATION_WINDOW, resolveForeground(ForegroundIdentity.Unknown, null, null).reason)
        assertEquals(ResolvedForeground(true, "com.tencent.mm", "com.tencent.mm.ui.LauncherUI", ForegroundUnknownReason.NONE), resolveForeground(wechatId, wechat.id, null))

        // recentEvents 记录决策与容量上限
        var now = 1_000L
        val tRing = ForegroundWindowTracker { now }
        val ov = ForegroundWindow(266, ForegroundWindowType.OTHER, isFocused = true)
        tRing.onWindowStateChanged(wechat.id, "com.tencent.mm", "L", listOf(wechat)); now = 1_200L
        tRing.onWindowStateChanged(ov.id, "dev.magina.gateway", "F", listOf(wechat, ov)); now = 1_300L
        tRing.onWindowStateChanged(277, null, null, listOf(wechat)); now = 1_400L
        tRing.onWindowsChanged(listOf(wechat))
        assertEquals(
            listOf(ForegroundEventDecision.ACCEPTED, ForegroundEventDecision.DROPPED_NOT_SELECTED, ForegroundEventDecision.DROPPED_NO_PACKAGE, ForegroundEventDecision.DROPPED_NO_CANDIDATE),
            tRing.recentEvents().map { it.decision },
        )
        assertEquals(listOf(1L, 2L, 3L, 4L), tRing.recentEvents().map { it.seq })
        repeat(40) { tRing.onWindowStateChanged(wechat.id, "com.tencent.mm", "L", listOf(wechat)) }
        assertTrue(tRing.recentEvents().size in 1..24)
        assertEquals(44L, tRing.recentEvents().last().seq)

        // pending -> published 记录
        val tPub = ForegroundWindowTracker { 0L }
        tPub.onWindowStateChanged(wechat.id, "com.tencent.mm", "L", emptyList())
        tPub.onWindowsChanged(listOf(wechat))
        assertEquals(listOf(ForegroundEventDecision.PENDING, ForegroundEventDecision.PUBLISHED_PENDING), tPub.recentEvents().map { it.decision })

        // 冷启动自举与真事件覆盖
        val tBoot = ForegroundWindowTracker { 0L }
        assertFalse(tBoot.bootstrapFromWindow(wechat.id, "", listOf(wechat)))
        assertFalse(tBoot.bootstrapFromWindow(77, "com.tencent.mm", listOf(wechat)))
        assertFalse(tBoot.bootstrapFromWindow(wechat.id, "com.tencent.mm", listOf(ForegroundWindow(wechat.id, ForegroundWindowType.INPUT_METHOD, isActive = true))))
        assertTrue(tBoot.bootstrapFromWindow(wechat.id, "com.tencent.mm", listOf(wechat)))
        assertEquals(ForegroundIdentity.Known(wechat.id, "com.tencent.mm", "", bootstrapped = true), tBoot.current())
        assertEquals(ForegroundEventDecision.BOOTSTRAPPED, tBoot.recentEvents().single().decision)
        assertTrue(tBoot.onWindowStateChanged(wechat.id, "com.tencent.mm", "com.tencent.mm.ui.LauncherUI", listOf(wechat)))
        assertEquals(wechatId, tBoot.current())
        assertFalse(resolveForeground(tBoot.current(), wechat.id, "com.tencent.mm").bootstrapped)

        // 自举绝不覆盖已有身份或掩盖 WINDOW_ID_MISMATCH
        val other = ForegroundWindow(99, ForegroundWindowType.APPLICATION, isActive = true)
        assertFalse(tBoot.bootstrapFromWindow(other.id, "com.android.settings", listOf(other)))
        assertEquals(ForegroundUnknownReason.WINDOW_ID_MISMATCH, resolveForeground(tBoot.current(), other.id, "com.android.settings").reason)

        // 同应用平行视界切窗延续；原窗消失或跨包一律拒绝
        val rightPane = ForegroundWindow(22, ForegroundWindowType.APPLICATION, isActive = true, isFocused = true)
        val tParallel = trackerAtWeChat()
        assertFalse(tParallel.continueSamePackageWindow(99, "com.tencent.mm", listOf(wechat.copy(id = 99))))
        assertFalse(tParallel.continueSamePackageWindow(99, "com.android.settings", listOf(other)))
        assertTrue(tParallel.continueSamePackageWindow(rightPane.id, "com.tencent.mm", listOf(wechat.copy(isActive = false, isFocused = false), rightPane)))
        assertEquals(ForegroundIdentity.Known(22, "com.tencent.mm", "", bootstrapped = true), tParallel.current())
        assertEquals(ForegroundEventDecision.SAME_PACKAGE_WINDOW_SWITCH, tParallel.recentEvents().last().decision)
    }

    @Test
    fun `window topology classification, pane assignment, point matching, and settleSnapshotWindows`() {
        assertEquals(WindowTopology.NONE, classifyWindowTopology(emptyList()))
        assertEquals(WindowTopology.NONE, classifyWindowTopology(listOf(AppWindowSlice(1, "p", 0, 0, 0, 100))))
        assertEquals(WindowTopology.SINGLE, classifyWindowTopology(listOf(AppWindowSlice(1, "p", 0, 0, 1200, 800), AppWindowSlice(2, null, 0, 0, 0, 0))))

        val sameApp = listOf(AppWindowSlice(10, "com.xingin.xhs", 0, 0, 1400, 1800), AppWindowSlice(11, "com.xingin.xhs", 1400, 0, 2800, 1800))
        val crossApp = listOf(AppWindowSlice(10, "com.xingin.xhs", 0, 0, 1400, 1800), AppWindowSlice(12, "com.jingdong.app.mall", 1400, 0, 2800, 1800))
        val transient = listOf(AppWindowSlice(10, "com.tencent.mm", 0, 0, 1400, 1800), AppWindowSlice(11, null, 1400, 0, 2800, 1800))
        assertEquals(WindowTopology.SAME_APP_MULTI, classifyWindowTopology(sameApp))
        assertEquals(WindowTopology.CROSS_OR_UNKNOWN_MULTI, classifyWindowTopology(crossApp))
        assertEquals(WindowTopology.CROSS_OR_UNKNOWN_MULTI, classifyWindowTopology(transient))

        // assignWindowPanes & matchSliceForPoint
        assertEquals(mapOf(10 to "left", 11 to "right"), assignWindowPanes(sameApp.reversed()))
        assertEquals(mapOf(1 to "left", 2 to "middle", 3 to "right"), assignWindowPanes(listOf(
            AppWindowSlice(1, "p", 0, 0, 800, 1600), AppWindowSlice(2, "p", 800, 0, 1800, 1600), AppWindowSlice(3, "p", 1800, 0, 2800, 1600),
        )))
        assertEquals(mapOf(31 to "top", 30 to "bottom"), assignWindowPanes(listOf(
            AppWindowSlice(30, "p", 0, 900, 1800, 1800), AppWindowSlice(31, "p", 0, 0, 1800, 900),
        )))
        assertEquals(mapOf(40 to "full", 41 to "full"), assignWindowPanes(listOf(
            AppWindowSlice(40, "p", 0, 0, 2800, 1800), AppWindowSlice(41, "p", 400, 300, 2400, 1500),
        )))
        assertEquals(10, matchSliceForPoint(sameApp, 700, 500)?.windowId)
        assertNull(matchSliceForPoint(sameApp, 3000, 500))
        assertEquals(101, matchSliceForPoint(listOf(AppWindowSlice(100, "p", 0, 0, 2800, 1800), AppWindowSlice(101, "p", 600, 400, 2200, 1400)), 1400, 900)?.windowId)

        // isTransientUnknownMultiWindow
        assertTrue(isTransientUnknownMultiWindow(transient))
        assertFalse(isTransientUnknownMultiWindow(crossApp))
        assertFalse(isTransientUnknownMultiWindow(crossApp + AppWindowSlice(13, null, 100, 100, 500, 500)))
        assertFalse(isTransientUnknownMultiWindow(listOf(AppWindowSlice(10, null, 0, 0, 1400, 1800), AppWindowSlice(11, "", 1400, 0, 2800, 1800))))
        assertFalse(isTransientUnknownMultiWindow(sameApp))

        // settleSnapshotWindows：跨包零等待拒；瞬态 4 次内收敛；中途变跨包停；持续未知 4 次后 E_BLOCKED
        val sCross = mutableListOf<Long>(); var rCross = 0
        assertEquals(ErrorCode.E_BLOCKED, assertThrows(GatewayError::class.java) {
            settleSnapshotWindows({ rCross++; crossApp }, { it }, { sCross += it })
        }.code)
        assertEquals(1, rCross); assertTrue(sCross.isEmpty())

        val resolved = listOf(AppWindowSlice(10, "com.tencent.mm", 0, 0, 1400, 1800), AppWindowSlice(11, "com.tencent.mm", 1400, 0, 2800, 1800))
        val frames = listOf(transient, transient, resolved); var idx = 0; val sOk = mutableListOf<Long>()
        val settled = settleSnapshotWindows({ frames[idx++] }, { it }, { sOk += it })
        assertEquals(WindowTopology.SAME_APP_MULTI, settled.topology)
        assertEquals(listOf(80L, 80L), sOk)

        val framesAbort = listOf(transient, crossApp); var idx2 = 0; val sAbort = mutableListOf<Long>()
        assertEquals(ErrorCode.E_BLOCKED, assertThrows(GatewayError::class.java) {
            settleSnapshotWindows({ framesAbort[idx2++] }, { it }, { sAbort += it })
        }.code)
        assertEquals(listOf(80L), sAbort)

        var rPersist = 0; val sPersist = mutableListOf<Long>()
        assertEquals(ErrorCode.E_BLOCKED, assertThrows(GatewayError::class.java) {
            settleSnapshotWindows({ rPersist++; transient }, { it }, { sPersist += it })
        }.code)
        assertEquals(5, rPersist); assertEquals(listOf(80L, 80L, 80L, 80L), sPersist)
    }

    @Test
    fun `shouldExposeWindow hides gateway overlays, IME, and all non-app windows while confirming`() {
        assertFalse(shouldExposeWindow(3, 1, 2, "dev.magina.gateway", "dev.magina.gateway", false))
        assertFalse(shouldExposeWindow(4, 1, 2, "dev.magina.gateway", "dev.magina.gateway", false))
        assertTrue(shouldExposeWindow(1, 1, 2, "dev.magina.gateway", "dev.magina.gateway", false))
        assertTrue(shouldExposeWindow(3, 1, 2, "com.vendor.overlay", "dev.magina.gateway", false))
        assertFalse(shouldExposeWindow(2, 1, 2, "com.vendor.ime", "dev.magina.gateway", false))
        assertFalse(shouldExposeWindow(3, 1, 2, null, "dev.magina.gateway", true))
        assertTrue(shouldExposeWindow(1, 1, 2, "com.tencent.mm", "dev.magina.gateway", true))
    }
}
