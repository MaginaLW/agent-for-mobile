package dev.magina.gateway.core

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class SafetyGateTest {
    private val enterArgs = JSONObject().put("key", "enter")
    private val ime1 = "ime|0123456789abcdef01234567"
    private val ime2 = "ime|fedcba9876543210fedcba98"
    private val node1 = "7|com.tencent.mm:id/chat_input|android.widget.EditText|com.tencent.mm|10,20,100,80"
    private val node2 = "9|com.tencent.mm:id/chat_input_v2|android.widget.EditText|com.tencent.mm|12,24,104,84"
    private val strict1 = FocusIdentity(IdentitySource.A11Y, node1, ime1)
    private val strict2 = FocusIdentity(IdentitySource.A11Y, node2, ime2)
    private val degraded = FocusIdentity(IdentitySource.IME_ONLY, null, ime1)
    private val bounds1 = "[10,20][100,80]"
    private val bounds2 = "[12,24][104,84]"
    private val msgText = "晚点到，先别等我"
    private val inputEv = InputCommitEvidence(1, "P0 安全硬门测试", "P0 安全硬门测试".length, InputCommitEvidence.sha256("P0 安全硬门测试"), strict1, true, 1_000, 61_000)
    private val prepTarget = PreparedTargetEvidence(1, "文件传输助手", "com.tencent.mm", strict1, bounds1, 1_000, 61_000)
    private val initCtx = SafetyContext("com.tencent.mm", ".ui.LauncherUI", 7, target = SafetyTarget(focusIdentity = strict1, focusedInputBounds = bounds1, inputCommitEvidence = inputEv, preparedTargetEvidence = prepTarget))
    private val degradedCtx = initCtx.copy(target = SafetyTarget(focusIdentity = degraded, focusedInputBounds = null, inputCommitEvidence = inputEv.copy(identity = degraded), preparedTargetEvidence = prepTarget.copy(identity = degraded, bounds = null)))

    private fun expectErr(code: ErrorCode, block: () -> Unit): GatewayError {
        try {
            block()
            fail("预期抛出 $code")
        } catch (e: GatewayError) {
            assertEquals(code, e.code)
            return e
        }
        throw AssertionError("unreachable")
    }

    private fun assertEnterBlocked(ctx: SafetyContext) {
        var confirms = 0; var execs = 0
        val gate = SafetyGate(SafetyPolicy(), { confirms++; true }, { ctx }, { fail("门前阻断不计执行失败") })
        expectErr(ErrorCode.E_BLOCKED) { gate.execute("press_key", Level.W, enterArgs) { _, _ -> execs++ } }
        assertEquals(0, confirms); assertEquals(0, execs)
    }

    private fun assertDriftStale(changed: SafetyContext, confirmed: SafetyContext = initCtx) {
        var reads = 0; var execs = 0; var fails = 0
        val gate = SafetyGate(SafetyPolicy(), { true }, { if (++reads == 1) confirmed else changed }, { fails++ })
        expectErr(ErrorCode.E_STALE_REF) { gate.execute("press_key", Level.W, enterArgs) { _, _ -> execs++ } }
        assertEquals(0, execs); assertEquals(0, fails)
    }

    @Test
    fun `rejection, timeout, single-use authorization, no confirmation-free tier, unlabeled click, and frozen args`() {
        var execs = 0; var fails = 0
        val rejectGate = SafetyGate(SafetyPolicy(), { false }, { initCtx }, { fails++ })
        expectErr(ErrorCode.E_BLOCKED) { rejectGate.execute("press_key", Level.W, enterArgs) { _, _ -> execs++ } }
        assertEquals(0, execs); assertEquals(0, fails)

        val timeoutErr = GatewayError(ErrorCode.E_CONFIRM_TIMEOUT, "等待确认超时")
        val timeoutGate = SafetyGate(SafetyPolicy(), { throw timeoutErr }, { initCtx }, { fails++ })
        assertSame(timeoutErr, expectErr(ErrorCode.E_CONFIRM_TIMEOUT) { timeoutGate.execute("press_key", Level.W, enterArgs) { _, _ -> execs++ } })
        assertEquals(0, execs); assertEquals(0, fails)

        // I/II 级均无免确认路径 + 无标签点击必确认
        for (target in listOf(SafetyTarget("r1", "发送", bounds = "[0,0][1,1]"), SafetyTarget("r1", "删除", bounds = "[0,0][1,1]"), SafetyTarget("icon", bounds = "[0,0][1,1]", source = "a11y"))) {
            var c = 0; var e = 0
            val g = SafetyGate(SafetyPolicy(), { c++; false }, { initCtx.copy(target = target) }, { fail("不计失败") })
            expectErr(ErrorCode.E_BLOCKED) { g.execute("ui_action", Level.W, JSONObject().put("ref", target.ref).put("action", "click")) { _, _ -> e++ } }
            assertEquals(1, c); assertEquals(0, e)
        }

        // 单次允许不授信下一次 + 成功回调 + 执行器故障计 1 次而 E_STALE_REF 计 0 次
        var calls = 0; var okCount = 0; var execCount = 0
        val singleUse = SafetyGate(SafetyPolicy(), { ++calls == 1 }, { initCtx }, { fail("拒绝不计失败") }, afterExecutionSuccess = { _, _ -> okCount++ })
        singleUse.execute("press_key", Level.W, enterArgs) { _, _ -> execCount++ }
        expectErr(ErrorCode.E_BLOCKED) { singleUse.execute("press_key", Level.W, enterArgs) { _, _ -> execCount++ } }
        assertEquals(2, calls); assertEquals(1, execCount); assertEquals(1, okCount)

        var recordedFail = 0
        val errGate = SafetyGate(SafetyPolicy(), { true }, { initCtx }, { recordedFail++ })
        expectErr(ErrorCode.E_VERIFY_FAIL) { errGate.execute("press_key", Level.W, enterArgs) { _, _ -> throw GatewayError(ErrorCode.E_VERIFY_FAIL, "fail") } }
        assertEquals(1, recordedFail)
        expectErr(ErrorCode.E_STALE_REF) { errGate.execute("press_key", Level.W, enterArgs) { _, _ -> throw GatewayError(ErrorCode.E_STALE_REF, "stale") } }
        assertEquals(1, recordedFail)

        // 参数快照冻结
        val orig = JSONObject().put("key", "home")
        var seenKey = ""
        SafetyGate(SafetyPolicy(), { fail("home 无需确认"); false }, { a -> a.put("key", "del"); orig.put("key", "enter"); initCtx }, {}).execute("press_key", Level.W, orig) { frozen, _ -> seenKey = frozen.getString("key") }
        assertEquals("home", seenKey); assertEquals("enter", orig.getString("key"))
    }

    @Test
    fun `unknown foreground blocks W and D before confirmation, allows R, and blocks post-confirm unknown foreground`() {
        val unknown = SafetyContext("fallback.pkg", "", -1, foregroundKnown = false)
        for (lvl in listOf(Level.W, Level.D)) {
            var c = 0; var e = 0
            val g = SafetyGate(SafetyPolicy(), { c++; true }, { unknown }, { fail("不计失败") })
            val err = expectErr(ErrorCode.E_BLOCKED) { g.execute("test", lvl, JSONObject()) { _, _ -> e++ } }
            assertEquals("safety", err.channel); assertEquals(0, c); assertEquals(0, e)
        }
        var rExec = 0
        val rVal = SafetyGate(SafetyPolicy(), { fail("R 无需确认"); false }, { unknown }, {}).execute("device_info", Level.R, JSONObject()) { _, ctx -> rExec++; ctx.foregroundKnown }
        assertEquals(false, rVal); assertEquals(1, rExec)

        var reads = 0
        val postUnknown = SafetyGate(SafetyPolicy(), { true }, { if (++reads == 1) initCtx else initCtx.copy(foregroundKnown = false) }, { fail("不计失败") })
        expectErr(ErrorCode.E_BLOCKED) { postUnknown.execute("press_key", Level.W, enterArgs) { _, _ -> fail("不得执行") } }
        assertEquals(2, reads)
    }

    @Test
    fun `strict post-confirm validation enforces hook order, context drift, readable text mutation, arg mutation, and revision tolerance`() {
        // hook 顺序：context-1 -> confirm -> hook -> context-2 -> executor；拒绝时不调 hook
        val order = mutableListOf<String>()
        var reads = 0
        SafetyGate(
            SafetyPolicy(),
            { order += "confirm"; true },
            { order += "ctx-${++reads}"; initCtx },
            { fail("不计失败") },
            afterConfirmationAllowed = { _, _, _ -> order += "hook" },
        ).execute("press_key", Level.W, enterArgs) { _, _ -> order += "exec" }
        assertEquals(listOf("ctx-1", "confirm", "hook", "ctx-2", "exec"), order)

        var denyHook = 0
        expectErr(ErrorCode.E_BLOCKED) { SafetyGate(SafetyPolicy(), { false }, { initCtx }, {}, afterConfirmationAllowed = { _, _, _ -> denyHook++ }).execute("press_key", Level.W, enterArgs) { _, _ -> } }
        assertEquals(0, denyHook)

        // 重读上下文异常 / 参数被篡改 / hook 切走前台 -> E_STALE_REF
        var r1 = 0
        expectErr(ErrorCode.E_STALE_REF) { SafetyGate(SafetyPolicy(), { true }, { if (++r1 == 1) initCtx else error("boom") }, {}).execute("press_key", Level.W, enterArgs) { _, _ -> fail("不得执行") } }
        val mutArgs = JSONObject().put("key", "enter")
        expectErr(ErrorCode.E_STALE_REF) { SafetyGate(SafetyPolicy(), { mutArgs.put("key", "home"); true }, { initCtx }, {}).execute("press_key", Level.W, mutArgs) { _, _ -> fail("不得执行") } }

        // 各类漂移 -> E_STALE_REF；仅 revision 变化允许
        val otherNode = FocusIdentity(IdentitySource.A11Y, node1.replace("chat_input", "search"), ime1)
        val otherSess = FocusIdentity(IdentitySource.A11Y, node1, ime2)
        for (drifted in listOf(
            initCtx.copy(packageName = "com.android.launcher"),
            initCtx.copy(activityName = ".plugin.SnsTimeLineUI"),
            initCtx.copy(target = initCtx.target!!.copy(focusIdentity = otherNode, inputCommitEvidence = inputEv.copy(identity = otherNode), preparedTargetEvidence = prepTarget.copy(identity = otherNode))),
            initCtx.copy(target = initCtx.target!!.copy(inputCommitEvidence = inputEv.copy(commitId = 2))),
            initCtx.copy(target = initCtx.target!!.copy(inputCommitEvidence = null)),
            initCtx.copy(target = initCtx.target!!.copy(preparedTargetEvidence = prepTarget.copy(preparedId = 2))),
            initCtx.copy(target = initCtx.target!!.copy(preparedTargetEvidence = null)),
            initCtx.copy(target = initCtx.target!!.copy(focusedInputBounds = "[0,0][1,1]", preparedTargetEvidence = prepTarget.copy(bounds = "[0,0][1,1]"))),
            initCtx.copy(target = initCtx.target!!.copy(focusIdentity = otherSess, inputCommitEvidence = inputEv.copy(identity = otherSess), preparedTargetEvidence = prepTarget.copy(identity = otherSess))),
            degradedCtx,
        )) {
            assertDriftStale(drifted)
        }
        val boot = initCtx.copy(activityName = "", identityBootstrapped = true)
        assertDriftStale(boot.copy(identityBootstrapped = false), confirmed = boot)

        // 确认期间 App 改写输入框文本 -> E_STALE_REF
        var text: String? = "P0 安全硬门测试"
        val store = InputCommitEvidenceStore(60_000) { 1_000L }.apply { record(text!!, strict1, true) }
        expectErr(ErrorCode.E_STALE_REF) {
            SafetyGate(SafetyPolicy(), { text = "App改写"; true }, { initCtx.copy(target = initCtx.target!!.copy(inputCommitEvidence = store.current(strict1, text))) }, {})
                .execute("press_key", Level.W, enterArgs) { _, _ -> fail("不得执行") }
        }

        // revision 单独变化放行 + 无 preparedTarget 常规回车放行
        var rev = 0; var revExec = 0
        SafetyGate(SafetyPolicy(), { true }, { initCtx.copy(revision = initCtx.revision + (++rev)) }, {}).execute("press_key", Level.W, enterArgs) { _, _ -> revExec++ }
        assertEquals(1, revExec)
        var regExec = 0
        SafetyGate(SafetyPolicy(), { d -> assertTrue(d.cardText("c").contains("未绑定会话标题")); true }, { initCtx.copy(target = initCtx.target!!.copy(preparedTargetEvidence = null)) }, {}).execute("press_key", Level.W, enterArgs) { _, _ -> regExec++ }
        assertEquals(1, regExec)

        // UI 目标 ref/text/desc/bounds/source 任意变化均 E_STALE_REF，且 OCR 单像素漂移明确报告新旧边框
        val uiArgs = JSONObject().put("ref", "send-btn").put("action", "click")
        val tgt = SafetyTarget("send-btn", "发送", "发送消息", "[40,60][90,85]", "ocr", windowPane = "right")
        val uiBefore = initCtx.copy(sameAppMultiWindow = true, target = tgt)
        for (mut in listOf(tgt.copy(ref = "other"), tgt.copy(text = "删除"), tgt.copy(description = "文件"), tgt.copy(bounds = "[40,60][91,85]"), tgt.copy(source = "a11y"), tgt.copy(windowPane = "left"))) {
            var r = 0
            val err = expectErr(ErrorCode.E_STALE_REF) {
                SafetyGate(SafetyPolicy(), { true }, { if (++r == 1) uiBefore else uiBefore.copy(target = mut) }, {}).execute("ui_action", Level.W, uiArgs) { _, _ -> fail("不得点击") }
            }
            if (mut.bounds == "[40,60][91,85]") assertEquals("确认后 UI 目标边框已变化：[40,60][90,85] → [40,60][91,85]", err.message)
        }
    }

    @Test
    fun `degraded IME_ONLY, multi-window IME_CURSOR_ANCHOR, and traditional OCR clicks enforce all safety redlines`() {
        // 1) 单窗 IME_ONLY 齐全证据确认后执行；缺证据/缺 OCR 读回/错配链路均门前 E_BLOCKED
        var degCards = 0; var degExec = 0
        SafetyGate(SafetyPolicy(), { d ->
            degCards++
            val card = d.cardText("abcdef123456")
            assertTrue(card.contains("已降级为 IME 单命名空间") && card.contains("文件传输助手") && card.contains("OCR 读回已通过"))
            true
        }, { degradedCtx }, {}).execute("press_key", Level.W, enterArgs) { _, _ -> degExec++ }
        assertEquals(1, degCards); assertEquals(1, degExec)

        for (bad in listOf(
            initCtx.copy(target = SafetyTarget(focusIdentity = strict1)),
            initCtx.copy(target = SafetyTarget()),
            degradedCtx.copy(target = degradedCtx.target!!.copy(inputCommitEvidence = inputEv.copy(identity = degraded, readbackVerified = false))),
            initCtx.copy(target = degradedCtx.target!!.copy(inputCommitEvidence = inputEv)),
            initCtx.copy(target = degradedCtx.target!!.copy(preparedTargetEvidence = prepTarget)),
            initCtx.copy(target = degradedCtx.target!!.copy(focusedInputBounds = bounds1)),
            initCtx.copy(target = initCtx.target!!.copy(focusedInputBounds = null)),
            degradedCtx.copy(sameAppMultiWindow = true, target = degradedCtx.target!!.copy(preparedTargetEvidence = null)), // 同应用多窗禁 IME_ONLY
        )) {
            assertEnterBlocked(bad)
        }

        // 2) 同应用多窗 IME_CURSOR_ANCHOR：缺 OCR/pane/bounds 均门前 E_BLOCKED；齐全经确认卡执行；批准后 6 类漂移均 E_STALE_REF
        val anchor = FocusIdentity.ofCursorAnchor(20, ime1)!!
        val anchorBounds = "[1048,1834][2578,1946]"
        val anchorInput = inputEv.copy(identity = anchor, readbackVerified = true)
        val anchorCtx = initCtx.copy(sameAppMultiWindow = true, target = SafetyTarget(focusIdentity = anchor, focusedInputBounds = anchorBounds, inputCommitEvidence = anchorInput, windowPane = "right"))
        for (bad in listOf(
            anchorCtx.copy(target = anchorCtx.target!!.copy(inputCommitEvidence = anchorInput.copy(readbackVerified = false))),
            anchorCtx.copy(target = anchorCtx.target!!.copy(windowPane = null)),
            anchorCtx.copy(target = anchorCtx.target!!.copy(windowPane = "")),
            anchorCtx.copy(target = anchorCtx.target!!.copy(focusedInputBounds = null)),
        )) {
            assertEnterBlocked(bad)
        }
        var anchorExec = 0
        SafetyGate(SafetyPolicy(), { d ->
            val card = d.cardText("c-anchor")
            assertTrue(card.contains("所在窗口：右侧窗口") && card.contains("IME 光标锚点归属窗口 #20") && card.contains(anchorBounds) && card.contains("OCR 读回已通过"))
            true
        }, { anchorCtx }, {}).execute("press_key", Level.W, enterArgs) { _, _ -> anchorExec++ }
        assertEquals(1, anchorExec)

        val win10 = FocusIdentity.ofCursorAnchor(10, ime1)!!
        val sess2 = FocusIdentity.ofCursorAnchor(20, ime2)!!
        for (drifted in listOf(
            anchorCtx.copy(target = anchorCtx.target!!.copy(focusIdentity = win10, inputCommitEvidence = anchorInput.copy(identity = win10))),
            anchorCtx.copy(target = anchorCtx.target!!.copy(windowPane = "left")),
            anchorCtx.copy(target = anchorCtx.target!!.copy(focusedInputBounds = "[1048,1820][2578,1946]")),
            anchorCtx.copy(target = anchorCtx.target!!.copy(focusIdentity = degraded, focusedInputBounds = null, inputCommitEvidence = anchorInput.copy(identity = degraded))),
            anchorCtx.copy(target = anchorCtx.target!!.copy(focusIdentity = sess2, inputCommitEvidence = anchorInput.copy(identity = sess2))),
            anchorCtx.copy(sameAppMultiWindow = false),
        )) {
            assertDriftStale(drifted, confirmed = anchorCtx)
        }

        // 3) 繁体 OCR 点击确认与敏感目标门前阻断
        for (w in listOf("發送", "刪除", "確認")) {
            var c = 0; var e = 0
            val g = SafetyGate(SafetyPolicy(), { c++; false }, { initCtx.copy(target = SafetyTarget("o1", w, bounds = "[10,20][90,60]", source = "ocr")) }, {})
            expectErr(ErrorCode.E_BLOCKED) { g.execute("ui_action", Level.W, JSONObject().put("ref", "o1").put("action", "click")) { _, _ -> e++ } }
            assertEquals(1, c); assertEquals(0, e)
        }
        var sensC = 0
        expectErr(ErrorCode.E_BLOCKED) {
            SafetyGate(SafetyPolicy(sensitiveTargets = listOf("保密联系人")), { sensC++; true }, { initCtx.copy(target = SafetyTarget("o2", "保密聯繫人", bounds = "[10,20][90,60]", source = "ocr")) }, {})
                .execute("ui_action", Level.W, JSONObject().put("ref", "o2").put("action", "click")) { _, _ -> fail("不得执行") }
        }
        assertEquals(0, sensC)
    }

    @Test
    fun `semantic intent handles 300s wait, 120s rebuild, drift tolerance, timeout, mismatch, channel block, I-tier zero wait, 360s TTL, and non-resurrection`() {
        fun makeSemanticGate(
            now: () -> Long,
            sleep: (Long) -> Unit,
            inStore: InputCommitEvidenceStore,
            prepStore: PreparedTargetEvidenceStore,
            fg: () -> String?,
            ctxProv: (JSONObject) -> SafetyContext,
            reader: IntentEvidenceReader,
            confirmer: (SafetyDecision.ConfirmationRequired, ApprovalIntent, String, String) -> IntentConfirmationResult,
            notes: MutableList<String> = mutableListOf(),
            liveId: () -> FocusIdentity = { strict1 },
            liveBounds: () -> String = { bounds1 },
            pollMs: Long = 250L,
        ): SafetyGate {
            val timing = IntentApprovalTiming()
            return SafetyGate(
                SafetyPolicy(), { false }, ctxProv, {},
                semanticIntent = SemanticIntentConfig(
                    timing = timing,
                    dependenciesForTier = { t -> if (t == RiskTier.RETRACTABLE) IntentApprovalDependencies(t, timing, reader) else IntentApprovalDependencies(t, timing) },
                    clock = now, sleep = sleep, foregroundPollIntervalMs = pollMs,
                    intentIdGenerator = { "intent-fixed-id" }, confirmationIdGenerator = { "c-fixed-1" }, nonceGenerator = { "nonce-secret" },
                    intentConfirmer = confirmer, currentForegroundPackage = fg,
                    installRebuiltEvidence = { approved, rebuilt ->
                        val id = liveId()
                        inStore.installRebuilt(rebuilt, approved.preview, approved.ocrBaseline, id, true)
                        prepStore.installRebuilt(rebuilt, id, liveBounds())
                        true
                    },
                    onAuditNote = { notes.add(it) },
                ),
            )
        }

        // 1) II 级回车离场 150s（>120s 证据 TTL，<300s 等待预算）+ activity/focus/bounds 全漂移 -> 重建并放行
        var now = 1_000L
        val in1 = InputCommitEvidenceStore(120_000L) { now }.apply { record(msgText, strict1, true) }
        val pr1 = PreparedTargetEvidenceStore(120_000L) { now }.apply { record("文件传输助手", "com.tencent.mm", strict1, bounds1) }
        var pkg = "com.tencent.mm"; var act = ".ui.LauncherUI"; var boot = false; var id = strict1; var b = bounds1; var sleeps = 0; var reads = 0
        val notes = mutableListOf<String>()
        val g1 = makeSemanticGate({ now }, { ms ->
            sleeps++; now += ms
            if (sleeps == 2) { now += 150_000L; pkg = "com.tencent.mm"; act = ".ui.chatting.ChattingUI"; boot = true; id = strict2; b = bounds2 }
        }, in1, pr1, { pkg }, {
            SafetyContext(pkg, act, 10L + sleeps, true, boot, target = SafetyTarget(focusIdentity = id, focusedInputBounds = b, inputCommitEvidence = in1.current(id), preparedTargetEvidence = pr1.current(pkg, id, b)))
        }, { reads++; IntentApprovalFixtures.readback() }, { _, _, cid, n -> now += 5_000L; pkg = "com.android.launcher"; IntentConfirmationResult(true, ApprovalChannel.OVERLAY, cid, n) }, notes, { id }, { b })
        assertEquals(".ui.chatting.ChattingUI", g1.execute("press_key", Level.W, enterArgs) { _, c -> c.activityName })
        assertEquals(1, reads)
        assertTrue(notes.containsAll(listOf("intent_wait=recovered", "intent_evidence=rebuilt", "intent_match=matched")))

        // 2) 前台等待超 300s / 重建内容篡改或为空 -> E_STALE_REF 且 0 执行
        now = 1_000L
        val in2 = InputCommitEvidenceStore(120_000L) { now }.apply { record(msgText, strict1, true) }
        val pr2 = PreparedTargetEvidenceStore(120_000L) { now }.apply { record("文件传输助手", "com.tencent.mm", strict1, bounds1) }
        var pkg2 = "com.tencent.mm"
        val timeoutGate = makeSemanticGate({ now }, { now += it }, in2, pr2, { pkg2 }, {
            SafetyContext(pkg2, ".ui.LauncherUI", 1, true, target = SafetyTarget(focusIdentity = strict1, focusedInputBounds = bounds1, inputCommitEvidence = in2.current(strict1), preparedTargetEvidence = pr2.current("com.tencent.mm", strict1, bounds1)))
        }, { error("超时不应读回") }, { _, _, cid, n -> pkg2 = "com.android.launcher"; IntentConfirmationResult(true, ApprovalChannel.OVERLAY, cid, n) }, pollMs = 50_000L)
        expectErr(ErrorCode.E_STALE_REF) { timeoutGate.execute("press_key", Level.W, enterArgs) { _, _ -> fail("不得执行") } }

        for (tampered in listOf("被手改", null)) {
            now = 1_000L; var p = "com.tencent.mm"; var s = 0
            val iS = InputCommitEvidenceStore(120_000L) { now }.apply { record(msgText, strict1, true) }
            val pS = PreparedTargetEvidenceStore(120_000L) { now }.apply { record("文件传输助手", "com.tencent.mm", strict1, bounds1) }
            val tg = makeSemanticGate({ now }, { ms -> s++; now += ms; if (s == 1) { now += 140_000L; p = "com.tencent.mm" } }, iS, pS, { p }, {
                SafetyContext(p, ".ui.LauncherUI", 1, true, target = SafetyTarget(focusIdentity = strict1, focusedInputBounds = bounds1, inputCommitEvidence = iS.current(strict1), preparedTargetEvidence = pS.current("com.tencent.mm", strict1, bounds1)))
            }, { IntentApprovalFixtures.readback().copy(content = tampered) }, { _, _, cid, n -> p = "com.android.launcher"; IntentConfirmationResult(true, ApprovalChannel.OVERLAY, cid, n) })
            expectErr(ErrorCode.E_STALE_REF) { tg.execute("press_key", Level.W, enterArgs) { _, _ -> fail("不得执行") } }
        }

        // 3) 非 OVERLAY 通道（NOTIFICATION / null）直接 E_BLOCKED；缺失 evidenceReader 弹卡前即抛 IllegalArgumentException
        for (ch in listOf(ApprovalChannel.NOTIFICATION, null)) {
            now = 1_000L
            val iS = InputCommitEvidenceStore(120_000L) { now }.apply { record(msgText, strict1, true) }
            val pS = PreparedTargetEvidenceStore(120_000L) { now }.apply { record("文件传输助手", "com.tencent.mm", strict1, bounds1) }
            val chGate = makeSemanticGate({ now }, { now += it }, iS, pS, { "com.tencent.mm" }, {
                SafetyContext("com.tencent.mm", ".ui.LauncherUI", 1, true, target = SafetyTarget(focusIdentity = strict1, focusedInputBounds = bounds1, inputCommitEvidence = iS.current(strict1), preparedTargetEvidence = pS.current("com.tencent.mm", strict1, bounds1)))
            }, { error("不应读回") }, { _, _, cid, n -> IntentConfirmationResult(true, ch, cid, n) })
            expectErr(ErrorCode.E_BLOCKED) { chGate.execute("press_key", Level.W, enterArgs) { _, _ -> fail("不得执行") } }
        }

        now = 1_000L; var missingCards = 0
        val inMiss = InputCommitEvidenceStore(120_000L) { now }.apply { record(msgText, strict1, true) }
        val prMiss = PreparedTargetEvidenceStore(120_000L) { now }.apply { record("文件传输助手", "com.tencent.mm", strict1, bounds1) }
        val missingReaderGate = SafetyGate(
            SafetyPolicy(), { missingCards++; true },
            { SafetyContext("com.tencent.mm", ".ui.LauncherUI", 1, true, target = SafetyTarget(focusIdentity = strict1, focusedInputBounds = bounds1, inputCommitEvidence = inMiss.current(strict1), preparedTargetEvidence = prMiss.current("com.tencent.mm", strict1, bounds1))) },
            {},
            semanticIntent = SemanticIntentConfig(IntentApprovalTiming(), { t -> IntentApprovalDependencies(t, IntentApprovalTiming(), null) }, { now }, confirmationIdGenerator = { "c" }, intentConfirmer = { _, _, cid, n -> missingCards++; IntentConfirmationResult(true, ApprovalChannel.OVERLAY, cid, n) }, currentForegroundPackage = { "com.tencent.mm" }, installRebuiltEvidence = { _, _ -> false }),
        )
        assertTrue(runCatching { missingReaderGate.execute("press_key", Level.W, enterArgs) { _, _ -> } }.exceptionOrNull() is IllegalArgumentException)
        assertEquals(0, missingCards)

        // 4) I 级零等待预算 + II 级 ui_action 发送延迟重建且审计不泄密 + 360s intentTtl 过期 + 执行失败不复活意图
        now = 1_000L; var iSleeps = 0; var iPkg = "com.tencent.mm"
        val iIn = InputCommitEvidenceStore(120_000L) { now }.apply { record("支付密码确认", strict1, true) }
        val iPr = PreparedTargetEvidenceStore(120_000L) { now }.apply { record("支付密码确认页", "com.tencent.mm", strict1, bounds1) }
        val irrevGate = makeSemanticGate({ now }, { iSleeps++; now += it }, iIn, iPr, { iPkg }, {
            SafetyContext(iPkg, ".PayUI", 1, true, target = SafetyTarget(focusIdentity = strict1, focusedInputBounds = bounds1, inputCommitEvidence = iIn.current(strict1), preparedTargetEvidence = iPr.current("com.tencent.mm", strict1, bounds1)))
        }, { error("I 级不读回") }, { _, _, cid, n -> iPkg = "com.android.launcher"; IntentConfirmationResult(true, ApprovalChannel.OVERLAY, cid, n) })
        expectErr(ErrorCode.E_STALE_REF) { irrevGate.execute("press_key", Level.W, enterArgs) { _, _ -> fail("不得执行") } }
        assertEquals(0, iSleeps)

        now = 1_000L; val secret = "私密待发消息-7291"; var uPkg = "com.tencent.mm"; var uId = strict1; var uB = bounds1; var uRef = "e:1"; var uSl = 0
        val uIn = InputCommitEvidenceStore(120_000L) { now }.apply { record(secret, strict1, true) }
        val uPr = PreparedTargetEvidenceStore(120_000L) { now }.apply { record("文件传输助手", "com.tencent.mm", strict1, bounds1) }
        val uNotes = mutableListOf<String>()
        val uiSendGate = makeSemanticGate({ now }, { ms ->
            uSl++; now += ms
            if (uSl == 1) { now += 150_000L; uPkg = "com.tencent.mm"; uId = strict2; uB = bounds2; uRef = "e:2" }
        }, uIn, uPr, { uPkg }, {
            SafetyContext(uPkg, ".ChattingUI", 10L + uSl, true, sameAppMultiWindow = true, target = SafetyTarget(uRef, "发送", "", "[2000,1800][2150,1900]", "a11y", uId, uB, uIn.current(uId), uPr.current(uPkg, uId, uB), "right"))
        }, { IntentEvidenceReadback("com.tencent.mm", "文件传输助手", secret, IntentReadbackChannel.OCR, IntentReadbackChannel.OCR) }, { _, _, cid, n -> uPkg = "com.android.launcher"; IntentConfirmationResult(true, ApprovalChannel.OVERLAY, cid, n) }, uNotes, { uId }, { uB })
        assertEquals("e:2", uiSendGate.execute("ui_action", Level.W, JSONObject().put("ref", "e:1").put("action", "click")) { _, c -> c.target?.ref })
        val joined = uNotes.joinToString(";")
        assertFalse(joined.contains(secret) || joined.contains("intent-fixed-id") || joined.contains("nonce-secret"))

        // 360s intentTtl 过期 (290s + 75s = 365s > 360s) & 执行失败不复活
        now = 1_000L; var ttlSl = 0
        val tIn = InputCommitEvidenceStore(120_000L) { now }.apply { record(msgText, strict1, true) }
        val tPr = PreparedTargetEvidenceStore(120_000L) { now }.apply { record("文件传输助手", "com.tencent.mm", strict1, bounds1) }
        val ttlGate = makeSemanticGate({ now }, { ms -> ttlSl++; now += ms; if (ttlSl == 1) now += 290_000L }, tIn, tPr, { if (ttlSl >= 1) "com.tencent.mm" else "com.android.launcher" }, {
            SafetyContext("com.tencent.mm", ".ui.LauncherUI", 1, true, target = SafetyTarget(focusIdentity = strict1, focusedInputBounds = bounds1, inputCommitEvidence = tIn.current(strict1), preparedTargetEvidence = tPr.current("com.tencent.mm", strict1, bounds1)))
        }, { now += 75_000L; IntentApprovalFixtures.readback() }, { _, _, cid, n -> IntentConfirmationResult(true, ApprovalChannel.OVERLAY, cid, n) })
        expectErr(ErrorCode.E_STALE_REF) { ttlGate.execute("press_key", Level.W, enterArgs) { _, _ -> fail("超 intentTtl 不得执行") } }

        now = 1_000L; var cards2 = 0
        tIn.record(msgText, strict1, true); tPr.record("文件传输助手", "com.tencent.mm", strict1, bounds1)
        val nonRes = makeSemanticGate({ now }, { now += it }, tIn, tPr, { "com.tencent.mm" }, {
            SafetyContext("com.tencent.mm", ".ui.LauncherUI", 1, true, target = SafetyTarget(focusIdentity = strict1, focusedInputBounds = bounds1, inputCommitEvidence = tIn.current(strict1), preparedTargetEvidence = tPr.current("com.tencent.mm", strict1, bounds1)))
        }, { IntentApprovalFixtures.readback() }, { _, _, cid, n -> cards2++; IntentConfirmationResult(cards2 == 1, ApprovalChannel.OVERLAY, cid, n) })
        expectErr(ErrorCode.E_VERIFY_FAIL) { nonRes.execute("press_key", Level.W, enterArgs) { _, _ -> throw GatewayError(ErrorCode.E_VERIFY_FAIL, "fail") } }
        expectErr(ErrorCode.E_BLOCKED) { nonRes.execute("press_key", Level.W, enterArgs) { _, _ -> fail("不得执行") } }
        assertEquals(2, cards2)
    }
}
