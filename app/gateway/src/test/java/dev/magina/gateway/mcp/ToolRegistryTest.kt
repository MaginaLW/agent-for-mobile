package dev.magina.gateway.mcp

import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.core.Level
import dev.magina.gateway.core.SafetyContext
import dev.magina.gateway.core.SafetyDecision
import dev.magina.gateway.core.SafetyGate
import dev.magina.gateway.core.SafetyPolicy
import dev.magina.gateway.core.SafetyTarget
import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class ToolRegistryTest {
    private val initialCtx = SafetyContext("dev.magina.fixture", ".TargetActivity", 7, target = SafetyTarget("r1", "发送", bounds = "[0,0][10,10]", source = "a11y"))
    private fun clickArgs() = JSONObject().put("ref", "r1").put("action", "click")
    private fun scope() = ToolRegistry.CallScope("ui_action", SafetyPolicy.fingerprint(clickArgs()))

    private inline fun <reified T : Throwable> expectErr(block: () -> Unit): T {
        try { block() } catch (e: Throwable) { if (e is T) return e; throw e }
        error("expected ${T::class.java.simpleName}")
    }

    @Test
    fun `tool catalog preserves all 24 tools, keeps retired tools unregistered, and honors channels and blocked-app rules`() {
        val listed = ToolRegistry.listToolsJson()
        val names = (0 until listed.length()).map { listed.getJSONObject(it).getString("name") }
        assertEquals(24, ToolCatalog.baseTools.size)
        assertEquals(ToolRegistry.tools.map { it.name }, names)
        for (retired in listOf("notification_reply", "ui_diff", "app_stop")) assertFalse(retired in names)

        val byName = ToolRegistry.tools.associateBy { it.name }
        assertEquals(Level.R, byName.getValue("notifications_list").level)
        assertEquals(Level.R, byName.getValue("skillpack_lookup").level)
        assertEquals(Level.R, byName.getValue("skill_macro_list").level)
        assertEquals(Level.W, byName.getValue("skill_macro_exec").level)
        assertEquals("api", ToolRegistry.channelOf("skillpack_lookup"))
        assertEquals("api", ToolRegistry.channelOf("skill_macro_list"))
        assertEquals("macro", ToolRegistry.channelOf("skill_macro_exec"))
        assertEquals("a11y", ToolRegistry.channelOf("ui_snapshot"))
        assertEquals("intent", ToolRegistry.channelOf("open_uri"))
        assertTrue("skillpack_lookup" in ToolRegistry.BLOCKED_APP_ALLOWED && "skill_macro_list" in ToolRegistry.BLOCKED_APP_ALLOWED)
        assertFalse("skill_macro_exec" in ToolRegistry.BLOCKED_APP_ALLOWED)
        assertTrue(byName.getValue("skill_macro_exec").description.let { it.contains("data.status") && it.contains("data.final_snapshot") })

        // safety.json 电商只读放行 vs 购买/删除/确认拦截
        var cursor: File? = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        val safetyFile = generateSequence(cursor) { it.parentFile }
            .flatMap { sequenceOf(File(it, "gateway/src/main/assets/skillpack/safety.json"), File(it, "app/gateway/src/main/assets/skillpack/safety.json")) }
            .first(File::isFile)
        val safety = JSONObject(safetyFile.readText())
        fun words(k: String) = safety.getJSONArray(k).let { arr -> (0 until arr.length()).map(arr::getString) }
        val policy = SafetyPolicy(words("danger_words"), words("send_words"), words("sensitive_targets"), words("action_confirm_words"))
        assertTrue(policy.assess("ui_action", Level.W, clickArgs(), SafetyContext("com.taobao.taobao", ".OrderList", 10, target = SafetyTarget("r1", "查看物流", bounds = "[0,0][100,40]", source = "a11y"))) is SafetyDecision.Allowed)
        for (danger in listOf("立即购买", "去结算", "删除订单", "确认", "确定")) {
            assertTrue(policy.assess("ui_action", Level.W, clickArgs(), SafetyContext("com.jingdong.app.mall", ".OrderDetail", 11, target = SafetyTarget("r1", danger, bounds = "[0,0][100,40]", source = "a11y"))) is SafetyDecision.ConfirmationRequired)
        }
    }

    @Test
    fun `call scope tracks context recheck marker, deduplicates audit tokens, and integrates with SafetyGate`() {
        val c0 = scope()
        c0.appendSafetyNote(ToolRegistry.originAuditToken(CallOrigin.MACRO))
        c0.appendSafetyNote(ToolRegistry.originAuditToken(CallOrigin.MACRO))
        c0.appendSafetyNote(ToolRegistry.OCR_REVERIFY_EXACT_NAV_NOTE)
        c0.appendSafetyNote(ToolRegistry.OCR_REVERIFY_EXACT_NAV_NOTE)
        assertEquals("origin=macro;ocr_reverify=exact_nav", c0.safetyNote)

        // 首次读不打 rechecked，二次读（无论成败）先打 ;context=rechecked
        val c1 = scope()
        assertSame(initialCtx, c1.readContext { assertEquals(1, c1.contextReads); assertFalse(c1.safetyNote.contains("context=rechecked")); initialCtx })
        val changed = initialCtx.copy(target = initialCtx.target!!.copy(text = "删除"))
        assertSame(changed, c1.readContext { assertEquals(2, c1.contextReads); assertEquals(";context=rechecked", c1.safetyNote); changed })
        val c2 = scope().apply { readContext { initialCtx } }
        val err = IllegalStateException("stale")
        assertSame(err, expectErr<IllegalStateException> { c2.readContext { throw err } })
        assertEquals(";context=rechecked", c2.safetyNote)

        // Gate 集成：初次读错不执行；复核异常转 E_STALE_REF；允许后一致执行；拒绝/改参/hook失败均止于复核前
        val failInit = scope()
        val initErr = IllegalStateException("init fail")
        assertSame(initErr, expectErr<IllegalStateException> {
            SafetyGate(SafetyPolicy(), { error("no confirm") }, { failInit.readContext { throw initErr } }, { error("no fail") }).execute("ui_action", Level.W, clickArgs()) { _, _ -> }
        })
        assertEquals(1, failInit.contextReads); assertFalse(failInit.safetyNote.contains("context=rechecked"))

        val failRecheck = scope()
        val staleErr = expectErr<GatewayError> {
            SafetyGate(SafetyPolicy(), { true }, { failRecheck.readContext { if (failRecheck.contextReads > 1) throw IllegalStateException("gone") else initialCtx } }, { error("no fail") })
                .execute("ui_action", Level.W, clickArgs()) { _, _ -> error("no exec") }
        }
        assertEquals(ErrorCode.E_STALE_REF, staleErr.code); assertEquals("safety", staleErr.channel); assertFalse(staleErr.retryable)
        assertEquals(";context=rechecked", failRecheck.safetyNote)

        val okScope = scope()
        var ran = 0
        assertEquals("ok", SafetyGate(SafetyPolicy(), { true }, { okScope.readContext { initialCtx } }, {}).execute("ui_action", Level.W, clickArgs()) { _, ctx ->
            assertSame(initialCtx, ctx); assertEquals(";context=rechecked", okScope.safetyNote); ran++; "ok"
        })
        assertEquals(2, okScope.contextReads); assertEquals(1, ran)

        for ((confirm, hook) in listOf<Pair<(JSONObject) -> Boolean, () -> Unit>>(
            { _: JSONObject -> false } to {},
            { a: JSONObject -> a.put("ref", "changed"); true } to {},
            { _: JSONObject -> true } to { throw GatewayError(ErrorCode.E_BLOCKED, "hook fail", "safety") },
        )) {
            val s = scope()
            val args = clickArgs()
            expectErr<GatewayError> {
                SafetyGate(SafetyPolicy(), { confirm(args) }, { s.readContext { initialCtx } }, {}, afterConfirmationAllowed = { _, _, _ -> hook() })
                    .execute("ui_action", Level.W, args) { _, _ -> error("no exec") }
            }
            assertEquals(1, s.contextReads); assertFalse(s.safetyNote.contains("context=rechecked"))
        }
    }

    @Test
    fun `exact_nav fallback eligibility and post-resolve recheck enforce ordinary 4-plus char OCR click only`() {
        val policy = SafetyPolicy(sensitiveTargets = listOf("秘密会话"))
        val base = SafetyContext("com.tencent.mm", ".ui.LauncherUI", 12, sameAppMultiWindow = true)
        val args = JSONObject().put("ref", "o:abc:1:7").put("action", "click")

        assertTrue(ToolRegistry.isExactNavFallbackEligible(policy, "click", true, "文件传输助手", "", "[216,282][498,326]", "ocr", "left", base, args))
        for (act in listOf("long_click", "scroll", "set_text", "focus")) {
            assertFalse(ToolRegistry.isExactNavFallbackEligible(policy, act, true, "文件传输助手", "", "[216,282][498,326]", "ocr", "left", base, JSONObject().put("ref", "o:abc:1:7").put("action", act)))
        }
        assertFalse(ToolRegistry.isExactNavFallbackEligible(policy, "click", false, "文件传输助手", "", "[216,282][498,326]", "a11y", "left", base, args))
        for (bad in listOf("", "返回", "123", "发送", "删除", "支付", "确认", "确认发送", "立即支付", "删除聊天", "秘密会话")) {
            assertFalse(ToolRegistry.isExactNavFallbackEligible(policy, "click", true, bad, "", "[216,282][498,326]", "ocr", "left", base, args))
        }

        ToolRegistry.requireExactNavStillAllowed(policy, args, base.copy(target = SafetyTarget("o:abc:1:7", "文件传输助手", bounds = "[216,282][498,326]", source = "ocr", windowPane = "left")))
        for (bad in listOf("确认发送", "删除聊天", "秘密会话", "")) {
            val e = expectErr<GatewayError> {
                ToolRegistry.requireExactNavStillAllowed(policy, args, base.copy(target = SafetyTarget("o:abc:1:7", bad, bounds = "[216,282][498,326]", source = "ocr", windowPane = "left")))
            }
            assertEquals(ErrorCode.E_BLOCKED, e.code); assertEquals("safety", e.channel)
        }
    }
}
