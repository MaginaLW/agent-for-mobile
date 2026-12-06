package dev.magina.gateway.a11y

import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** debug-only P0 微信目标准备宏状态机、视觉复核、焦点稳定性与安全边界单测。 */
class P0WeChatPrepareMacroTest {
    private fun expectErr(code: ErrorCode, block: () -> Unit): GatewayError =
        assertThrows(GatewayError::class.java, block).also { assertEquals(code, it.code) }

    private fun macro(adapter: P0WeChatPrepareAdapter, sensitive: List<String> = emptyList()) = P0WeChatPrepareMacro(
        adapter, P0WeChatPrepareConfig(30, 30, 30, 30, 10, 2, sensitive),
    )

    private fun el(
        ref: String, text: String, role: String = "text", desc: String = "", source: String = "a11y",
        confidence: Double? = null, cx: Int, cy: Int,
    ) = P0MacroElement(
        ref, role, text, desc, IntRect(cx - 50, cy - 25, cx + 50, cy + 25), source, confidence,
        when {
            (role == "input" && cy < 600) || text in setOf("搜索", "取消") -> P0ElementStage.SEARCH
            cy <= 240 -> P0ElementStage.TOOLBAR
            cy >= 1_400 -> P0ElementStage.BOTTOM_INPUT
            else -> P0ElementStage.CONTENT
        },
    )

    private fun snap(
        vararg elements: P0MacroElement, w: Int = 1_000, h: Int = 2_000, rev: Long = 1,
        gen: Long = 0, overlay: Boolean = false, ime: Boolean = false, inset: Int = 0,
    ) = P0MacroSnapshot(w, h, elements.toList(), rev, rev, 1, gen, overlay, ime, inset)

    private fun convSnap(
        vararg extra: P0MacroElement, w: Int = 1_000, h: Int = 2_000, rev: Long = 1,
        gen: Long = 0, ime: Boolean = false, inset: Int = 0,
    ) = snap(el("o-title", "文件传输助手", source = "ocr", confidence = 0.91, cx = w / 2, cy = 100), *extra, w = w, h = h, rev = rev, gen = gen, ime = ime, inset = inset)

    private fun chatListWithSearch() = snap(el("title", "微信", cx = 500, cy = 90), el("search", "搜索", cx = 500, cy = 260))
    private fun chatListWithTarget() = snap(el("title", "微信", cx = 500, cy = 90), el("search", "搜索", cx = 500, cy = 260), el("target", "文件传输助手", cx = 220, cy = 520))
    private fun strictFocus(id: String) = mutableListOf(
        P0MacroFocus(false, false, false, null),
        P0MacroFocus(true, true, true, id, editable = true, stage = P0ElementStage.BOTTOM_INPUT),
        P0MacroFocus(true, true, true, id, editable = true, stage = P0ElementStage.BOTTOM_INPUT),
    )
    private fun degradedFocus(id: String) = mutableListOf(
        P0MacroFocus(false, false, false, null),
        P0MacroFocus(false, true, true, id, sessionPackage = P0_WECHAT_PACKAGE),
        P0MacroFocus(false, true, true, id, sessionPackage = P0_WECHAT_PACKAGE),
    )

    private class FakeAdapter(
        private val fgs: MutableList<P0MacroForeground> = mutableListOf(P0MacroForeground(true, P0_WECHAT_PACKAGE)),
        private val snaps: MutableList<P0MacroSnapshot> = mutableListOf(),
        private val clickRes: MutableList<Boolean> = mutableListOf(),
        private val focuses: MutableList<P0MacroFocus> = mutableListOf(),
        private val repeatSnap: P0MacroSnapshot? = null,
        private val probeRes: Boolean = true,
    ) : P0WeChatPrepareAdapter {
        var snapCalls = 0; var freshCalls = 0; var queryCalls = 0; var probeCalls = 0
        val clicks = mutableListOf<String>(); var lastProbe: P0FocusProbe? = null
        private var now = 0L; private var lastSnap: P0MacroSnapshot? = null
        override fun foreground() = if (fgs.size > 1) fgs.removeAt(0) else fgs.first()
        override fun snapshot(): P0MacroSnapshot {
            snapCalls++
            return (if (snaps.isNotEmpty()) snaps.removeAt(0) else repeatSnap ?: lastSnap ?: error("no snap")).also { lastSnap = it }
        }
        override fun forceFreshVision() = snapshot().copy(visionGeneration = (++freshCalls).toLong())
        override fun enterFixedFileTransferQuery(): Boolean { queryCalls++; return true }
        override fun clickStage(action: P0StageRefAction): Boolean {
            clicks += when (action.stage) { P0RefStage.SEARCH_ENTRY -> "search"; P0RefStage.TARGET_CONVERSATION -> "target"; P0RefStage.INPUT_FIELD -> "input" }
            return if (clickRes.isNotEmpty()) clickRes.removeAt(0) else true
        }
        override fun probeFocus(probe: P0FocusProbe): Boolean { probeCalls++; lastProbe = probe; return probeRes }
        override fun focusedInput() = if (focuses.size > 1) focuses.removeAt(0) else focuses.firstOrNull() ?: P0MacroFocus(false, false, false, null)
        override fun monotonicMs() = now
        override fun sleep(ms: Long) { now += ms }
    }

    @Test
    fun `foreground, entry recognition, perception retry, and sensitive page checks fail closed`() {
        val unknownFg = FakeAdapter(fgs = mutableListOf(P0MacroForeground(false, P0_WECHAT_PACKAGE)))
        assertTrue(expectErr(ErrorCode.E_BLOCKED) { macro(unknownFg).run() }.message.orEmpty().contains("已知微信前台"))
        assertEquals(0, unknownFg.snapCalls)

        val otherFg = FakeAdapter(fgs = mutableListOf(P0MacroForeground(true, "com.android.launcher")))
        expectErr(ErrorCode.E_BLOCKED) { macro(otherFg).run() }
        assertTrue(otherFg.clicks.isEmpty())

        // 低置信 0.55 标题仍识别为聊天列表但无搜索入口止步 E_NOT_FOUND；低置信 0.64 搜索 ref 绝不点击
        for (s in listOf(
            snap(el("t", "微信", source = "ocr", confidence = 0.55, cx = 500, cy = 100)),
            snap(el("t", "微信", cx = 500, cy = 100)),
            snap(el("t", "微信", cx = 500, cy = 100), el("s", "搜索", source = "ocr", confidence = 0.64, cx = 500, cy = 260)),
        )) {
            val a = FakeAdapter(snaps = mutableListOf(s))
            assertTrue(expectErr(ErrorCode.E_NOT_FOUND) { macro(a).run() }.message.orEmpty().contains("搜索入口"))
            assertTrue(a.clicks.isEmpty())
        }

        // 首帧漏识经感知重试恢复并点击目标
        val list = chatListWithTarget()
        val retryA = FakeAdapter(snaps = mutableListOf(snap(), list), repeatSnap = list)
        assertTrue(expectErr(ErrorCode.E_TIMEOUT) { macro(retryA).run() }.message.orEmpty().contains("会话页"))
        assertEquals(listOf("target"), retryA.clicks); assertTrue(retryA.freshCalls >= 1)

        // 正文冒充标题、敏感页、注入敏感词、未识别页一律 E_BLOCKED
        val otherConv = snap(el("tb", "张三", source = "ocr", confidence = 0.94, cx = 500, cy = 100), el("m", "文件传输助手", source = "ocr", confidence = 0.93, cx = 500, cy = 700))
        val sens = snap(el("t", "微信", cx = 500, cy = 90), el("s", "搜索", cx = 500, cy = 260), el("d", "请输入支付密码完成转账", cx = 500, cy = 800))
        val injected = snap(el("t", "微信", cx = 500, cy = 90), el("s", "搜索", cx = 500, cy = 260), el("d", "需要短信验证码", cx = 500, cy = 800))
        val unknown = snap(el("t", "朋友圈", cx = 500, cy = 90))
        listOf(otherConv to emptyList(), sens to emptyList(), injected to listOf("验证码"), unknown to emptyList()).forEach { (s, words) ->
            val a = FakeAdapter(snaps = mutableListOf(s))
            expectErr(ErrorCode.E_BLOCKED) { macro(a, words).run() }
            assertEquals(0, a.probeCalls); assertTrue(a.clicks.isEmpty())
        }
    }

    @Test
    fun `navigation stages, fixed query validator, stage ref revalidation, and end-to-end success`() {
        // 点击失败与后置超时
        val searchFail = FakeAdapter(snaps = mutableListOf(chatListWithSearch()), clickRes = mutableListOf(false))
        expectErr(ErrorCode.E_VERIFY_FAIL) { macro(searchFail).run() }
        val targetFail = FakeAdapter(snaps = mutableListOf(chatListWithTarget()), clickRes = mutableListOf(false))
        expectErr(ErrorCode.E_VERIFY_FAIL) { macro(targetFail).run() }
        val searchTimeout = FakeAdapter(snaps = mutableListOf(chatListWithSearch()), repeatSnap = chatListWithSearch())
        assertTrue(expectErr(ErrorCode.E_TIMEOUT) { macro(searchTimeout).run() }.message.orEmpty().contains("搜索页"))

        val searchSurf = snap(el("si", "", role = "input", cx = 500, cy = 110), el("c", "取消", cx = 900, cy = 110))
        val lowTarget = snap(el("si", "", role = "input", cx = 500, cy = 110), el("t", "文件传输助手", source = "ocr", confidence = 0.64, cx = 220, cy = 520))
        val lowTargetA = FakeAdapter(snaps = mutableListOf(chatListWithSearch(), searchSurf, lowTarget), repeatSnap = lowTarget)
        expectErr(ErrorCode.E_TIMEOUT) { macro(lowTargetA).run() }
        assertEquals(listOf("search"), lowTargetA.clicks); assertEquals(1, lowTargetA.queryCalls)

        // 导航期出现敏感弹窗、前台丢失
        val blockedSearch = snap(el("si", "", role = "input", cx = 500, cy = 110), el("c", "取消", cx = 900, cy = 110), el("d", "请输入支付密码", cx = 500, cy = 700), el("t", "文件传输助手", cx = 220, cy = 900))
        expectErr(ErrorCode.E_BLOCKED) { macro(FakeAdapter(snaps = mutableListOf(chatListWithSearch(), blockedSearch))).run() }
        expectErr(ErrorCode.E_STALE_REF) {
            macro(FakeAdapter(fgs = mutableListOf(P0MacroForeground(true, P0_WECHAT_PACKAGE), P0MacroForeground(true, "com.android.launcher")), snaps = mutableListOf(chatListWithSearch()))).run()
        }

        // P0StageRefActionValidator & P0FixedQueryValidator
        val orig = chatListWithSearch().copy(visionGeneration = 3)
        val act = P0StageRefActionValidator.build(P0RefStage.SEARCH_ENTRY, orig)
        val fg = P0MacroForeground(true, P0_WECHAT_PACKAGE)
        expectErr(ErrorCode.E_STALE_REF) { P0StageRefActionValidator.revalidate(act, snap(el("t", "通讯录", cx = 500, cy = 100), gen = 4), fg, emptyList()) }
        expectErr(ErrorCode.E_STALE_REF) { P0StageRefActionValidator.revalidate(act, orig.copy(visionGeneration = 4, elements = orig.elements + el("d", "请输入支付密码", cx = 500, cy = 700)), fg, emptyList()) }
        expectErr(ErrorCode.E_STALE_REF) { P0StageRefActionValidator.revalidate(act, orig.copy(visionGeneration = 4, captureRevision = 99), fg, emptyList()) }

        val searchFocus = P0MacroFocus(true, true, true, "search", editable = true, stage = P0ElementStage.SEARCH)
        expectErr(ErrorCode.E_BLOCKED) { P0FixedQueryValidator.requireAllowed(convSnap(), fg, searchFocus, emptyList()) }
        expectErr(ErrorCode.E_BLOCKED) { P0FixedQueryValidator.requireAllowed(searchSurf, fg, searchFocus.copy(editable = false), emptyList()) }

        // 完整端到端成功路径与 JSON 契约 + 能力面反射红线
        val targetSurf = snap(el("si", "", role = "input", cx = 500, cy = 110), el("t", "文件传输助手", cx = 220, cy = 520))
        val convWithInput = convSnap(el("in", "", role = "input", cx = 500, cy = 1750))
        val okA = FakeAdapter(snaps = mutableListOf(chatListWithSearch(), searchSurf, targetSurf, convWithInput), focuses = strictFocus("fp-a"))
        val res = macro(okA).run()
        assertTrue(res.ready && !res.usedCoordinateFallback)
        assertEquals(listOf("search", "target", "input"), okA.clicks); assertEquals(0, okA.probeCalls)
        val json = res.toJson()
        assertEquals(P0_PREPARE_MACRO_NAME, json.getString("name"))
        assertFalse(json.has("macro"))
        assertEquals("fp-a", json.getString("focused_input_fingerprint"))

        val methods = P0WeChatPrepareAdapter::class.java.methods
        val fixedQ = methods.single { it.name == "enterFixedFileTransferQuery" }
        assertEquals(0, fixedQ.parameterCount)
        val others = methods.filterNot { it == fixedQ }.map { it.name.lowercase() }
        assertFalse(others.any { it.contains("type") || it.contains("text") || it.contains("enter") || it.contains("key") || it.contains("confirm") || it.contains("decision") })
    }

    @Test
    fun `coordinate probe validates geometry, OCR tiers, popups, revalidation drift, and never retries`() {
        // 输入框 ref 失败不降级盲点；低置信输入框 ref 不点击也不盲点
        val refFail = FakeAdapter(snaps = mutableListOf(convSnap(el("in", "", role = "input", cx = 500, cy = 1750))), clickRes = mutableListOf(false))
        expectErr(ErrorCode.E_VERIFY_FAIL) { macro(refFail).run() }; assertEquals(0, refFail.probeCalls)
        val lowIn = FakeAdapter(snaps = mutableListOf(convSnap(el("in", "输入消息", role = "input", source = "ocr", confidence = 0.64, cx = 500, cy = 1945))))
        expectErr(ErrorCode.E_BLOCKED) { macro(lowIn).run() }; assertEquals(0, lowIn.probeCalls); assertTrue(lowIn.clicks.isEmpty())

        // 仅 OCR 标题的空白输入框允许一次中心盲点
        val ocrOnly = snap(el("o-t", "文件传输助手", source = "ocr", confidence = 0.91, cx = 500, cy = 100), el("msg", "昨日文件已收到", source = "ocr", confidence = 0.83, cx = 500, cy = 800), rev = 30)
        val probeOk = FakeAdapter(snaps = mutableListOf(ocrOnly), focuses = strictFocus("fp-ocr"))
        val pRes = macro(probeOk).run()
        assertTrue(pRes.ready && pRes.usedCoordinateFallback); assertEquals(1, probeOk.probeCalls)
        val p = requireNotNull(probeOk.lastProbe)
        assertTrue(p.region.contains(p.x, p.y) && p.region.left >= 200 && p.region.right <= 800 && p.region.top >= 1600)

        // 识别级 0.64 标题允许进入盲点（最终卡在无焦点超时而非标题置信度）
        val midTitle = snap(el("o-t", "文件传输助手", source = "ocr", confidence = 0.64, cx = 500, cy = 100))
        val midA = FakeAdapter(snaps = mutableListOf(midTitle), repeatSnap = midTitle)
        assertTrue(expectErr(ErrorCode.E_TIMEOUT) { macro(midA).run() }.message.orEmpty().contains("IME 未激活"))
        assertEquals(1, midA.probeCalls)

        // 横屏、IME 可见、异常 inset、0x0 几何、0.3 标题、弹窗、候选区有文字、发送控件一律 E_BLOCKED 零盲点
        listOf(
            convSnap(w = 2000, h = 1000), convSnap(ime = true), convSnap(inset = 180), convSnap(w = 0, h = 0),
            snap(el("o-t", "文件传输助手", source = "ocr", confidence = 0.3, cx = 500, cy = 100)),
            convSnap(el("d1", "发送给：文件传输助手", cx = 500, cy = 700), el("d2", "取消", role = "button", cx = 350, cy = 1250), el("d3", "确定", role = "button", cx = 650, cy = 1250)),
            convSnap(el("txt", "尚未清空", source = "ocr", confidence = 0.88, cx = 500, cy = 1945)),
            convSnap(el("send", "发送消息", role = "button", cx = 850, cy = 1800)),
        ).forEach { bad ->
            val a = FakeAdapter(snaps = mutableListOf(bad))
            expectErr(ErrorCode.E_BLOCKED) { macro(a).run() }
            assertEquals(0, a.probeCalls)
        }

        // 动作瞬间复核漂移：revision/标题/弹窗/前台变化、复用 visionGeneration、overlay、captureRevision 错配
        expectErr(ErrorCode.E_STALE_REF) { macro(FakeAdapter(snaps = mutableListOf(convSnap(rev = 40), convSnap(rev = 41)))).run() }
        expectErr(ErrorCode.E_STALE_REF) { macro(FakeAdapter(snaps = mutableListOf(convSnap(rev = 50), snap(el("o-t", "其他会话", source = "ocr", confidence = 0.92, cx = 500, cy = 100), rev = 50)))).run() }
        expectErr(ErrorCode.E_STALE_REF) { macro(FakeAdapter(snaps = mutableListOf(convSnap(rev = 60), convSnap(el("d", "确认发送", role = "button", cx = 500, cy = 1000), rev = 60)))).run() }
        expectErr(ErrorCode.E_STALE_REF) {
            macro(FakeAdapter(fgs = mutableListOf(P0MacroForeground(true, P0_WECHAT_PACKAGE), P0MacroForeground(true, P0_WECHAT_PACKAGE), P0MacroForeground(true, "com.android.launcher")), snaps = mutableListOf(convSnap()))).run()
        }

        val base = convSnap(gen = 7)
        val built = requireNotNull(P0FocusProbeValidator.build(base, emptyList()))
        val fg = P0MacroForeground(true, P0_WECHAT_PACKAGE)
        expectErr(ErrorCode.E_STALE_REF) { P0FocusProbeValidator.revalidateForAction(built, base, fg, emptyList()) }
        val validNext = P0FocusProbeValidator.revalidateForAction(built, convSnap(gen = 8), fg, emptyList())
        assertEquals(8L, validNext.proof.visionGeneration)
        expectErr(ErrorCode.E_STALE_REF) { P0FocusProbeValidator.revalidateForAction(validNext, convSnap(gen = 9).copy(blockingOverlay = true), fg, emptyList()) }
        expectErr(ErrorCode.E_STALE_REF) { P0FocusProbeValidator.revalidateForAction(built, convSnap(gen = 8).copy(captureRevision = 99), fg, emptyList()) }

        // 探针失败不重试
        val failProbe = FakeAdapter(snaps = mutableListOf(convSnap()), probeRes = false)
        expectErr(ErrorCode.E_VERIFY_FAIL) { macro(failProbe).run() }
        assertEquals(1, failProbe.probeCalls)
    }

    @Test
    fun `focus readiness, degraded IME-only rules, stability sampling, and final rechecks fail closed`() {
        // 已聚焦严格链跳过点击与盲点
        val already = FakeAdapter(
            snaps = mutableListOf(snap(el("t", "文件传输助手", cx = 500, cy = 100))),
            focuses = mutableListOf(
                P0MacroFocus(true, true, true, "fp-a", editable = true, stage = P0ElementStage.BOTTOM_INPUT),
                P0MacroFocus(true, true, true, "fp-a", editable = true, stage = P0ElementStage.BOTTOM_INPUT),
            ),
        )
        assertTrue(macro(already).run().ready && already.clicks.isEmpty() && already.probeCalls == 0)

        // 降级链接受 IME-only 与残留非输入节点，但永不短路已有会话
        val degRes = macro(FakeAdapter(snaps = mutableListOf(convSnap()), focuses = degradedFocus("ime|0123456789abcdef01234567"))).run()
        assertTrue(degRes.ready && degRes.imeOnlyIdentity && degRes.toJson().getString("identity_source") == "ime_only" && !degRes.toJson().getBoolean("input_focused"))

        val residual = P0MacroFocus(true, true, true, "ime|0123456789abcdef01234567", focused = false, editable = false, stage = P0ElementStage.SEARCH, sessionPackage = P0_WECHAT_PACKAGE)
        assertTrue(macro(FakeAdapter(snaps = mutableListOf(convSnap()), focuses = mutableListOf(P0MacroFocus(false, false, false, null), residual, residual))).run().imeOnlyIdentity)

        val preExisting = FakeAdapter(snaps = mutableListOf(convSnap()), focuses = mutableListOf(P0MacroFocus(false, true, true, "ime|0123456789abcdef01234567", sessionPackage = P0_WECHAT_PACKAGE)))
        assertTrue(macro(preExisting).run().imeOnlyIdentity && preExisting.probeCalls == 1)

        // 焦点默认值、非编辑焦点、异包会话、IME/IC/空指纹超时
        assertFalse(P0MacroFocus(true, true, true, "fp-a").readyAt(P0ElementStage.BOTTOM_INPUT, P0_WECHAT_PACKAGE))
        val nonEditErr = expectErr(ErrorCode.E_TIMEOUT) {
            macro(FakeAdapter(snaps = mutableListOf(convSnap()), focuses = mutableListOf(P0MacroFocus(true, true, true, "fp-a", focused = true, editable = false, stage = P0ElementStage.BOTTOM_INPUT, nodeSummary = "cls=Button")))).run()
        }
        assertTrue(nonEditErr.message.orEmpty().contains("a11y 焦点证据错配") && nonEditErr.message.orEmpty().contains("cls="))
        assertTrue(expectErr(ErrorCode.E_TIMEOUT) { macro(FakeAdapter(snaps = mutableListOf(convSnap()), focuses = mutableListOf(P0MacroFocus(false, true, true, "ime|fedcba9876543210fedcba98", sessionPackage = "com.android.launcher")))).run() }.message.orEmpty().contains("IME 会话不属于微信"))
        assertTrue(expectErr(ErrorCode.E_TIMEOUT) { macro(FakeAdapter(snaps = mutableListOf(convSnap()), focuses = mutableListOf(P0MacroFocus(true, false, true, "fp", editable = true, stage = P0ElementStage.BOTTOM_INPUT)))).run() }.message.orEmpty().contains("IME"))
        assertTrue(expectErr(ErrorCode.E_TIMEOUT) { macro(FakeAdapter(snaps = mutableListOf(convSnap()), focuses = mutableListOf(P0MacroFocus(true, true, false, "fp", editable = true, stage = P0ElementStage.BOTTOM_INPUT)))).run() }.message.orEmpty().contains("InputConnection"))
        expectErr(ErrorCode.E_TIMEOUT) { macro(FakeAdapter(snaps = mutableListOf(convSnap()), focuses = mutableListOf(P0MacroFocus(true, true, true, "", editable = true, stage = P0ElementStage.BOTTOM_INPUT)))).run() }

        // 稳定性采样期来源漂移/指纹漂移，终验会话/敏感面/连接会话变化一律 E_STALE_REF
        expectErr(ErrorCode.E_STALE_REF) {
            macro(FakeAdapter(snaps = mutableListOf(convSnap()), focuses = mutableListOf(
                P0MacroFocus(false, false, false, null),
                P0MacroFocus(false, true, true, "fp", sessionPackage = P0_WECHAT_PACKAGE),
                P0MacroFocus(true, true, true, "fp", editable = true, stage = P0ElementStage.BOTTOM_INPUT, sessionPackage = P0_WECHAT_PACKAGE),
            ))).run()
        }
        expectErr(ErrorCode.E_STALE_REF) {
            macro(FakeAdapter(snaps = mutableListOf(convSnap()), focuses = mutableListOf(
                P0MacroFocus(true, true, true, "fp-a", editable = true, stage = P0ElementStage.BOTTOM_INPUT),
                P0MacroFocus(true, true, true, "fp-b", editable = true, stage = P0ElementStage.BOTTOM_INPUT),
            ))).run()
        }
        val convIn = convSnap(el("in", "", role = "input", cx = 500, cy = 1750))
        expectErr(ErrorCode.E_STALE_REF) { macro(FakeAdapter(snaps = mutableListOf(convIn, chatListWithSearch()), focuses = strictFocus("fp-a"))).run() }
        expectErr(ErrorCode.E_STALE_REF) { macro(FakeAdapter(snaps = mutableListOf(convIn, convSnap(el("d", "请输入支付密码", cx = 500, cy = 900))), focuses = strictFocus("fp-a"))).run() }
        expectErr(ErrorCode.E_STALE_REF) {
            macro(FakeAdapter(snaps = mutableListOf(convSnap()), focuses = mutableListOf(
                P0MacroFocus(true, true, true, "fp-a", editable = true, stage = P0ElementStage.BOTTOM_INPUT),
                P0MacroFocus(true, true, true, "fp-a", editable = true, stage = P0ElementStage.BOTTOM_INPUT),
                P0MacroFocus(true, true, true, "fp-b", editable = true, stage = P0ElementStage.BOTTOM_INPUT),
            ))).run()
        }
    }
}
