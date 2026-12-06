package dev.magina.gateway.tools

import dev.magina.gateway.BuildConfig
import dev.magina.gateway.core.Audit
import dev.magina.gateway.core.Envelope
import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.util.concurrent.Callable
import java.util.concurrent.Executors

/** 分享/Intent/深链/app_launch 的落地判据、漂移拦截与 R5 观测轨迹单测。 */
class IntentAndLaunchToolsTest {
    @get:Rule val folder = TemporaryFolder()

    private val wechat = "com.tencent.mm"
    private val shareImg = "com.tencent.mm.ui.tools.ShareImgUI"
    private val retransmit = "com.tencent.mm.ui.transmit.MsgRetransmitUI"
    private val splash = "com.tencent.mm.ui.WeChatSplashActivity"

    private class Clock {
        var now = 100L
        val sleeps = mutableListOf<Long>()
        fun sleep(ms: Long) { sleeps += ms; now += ms }
    }

    private fun obs(id: String, clock: Clock) = IntentSendObservation(42, "process-one", id) { clock.now }
    private fun obsJson(v: IntentSendObservation) = JSONObject(v.auditNote().substringAfter(";r5_observation="))

    @Test
    fun `isAcceptableLanding enforces package and exact activity whitelist`() {
        assertFalse(isAcceptableLanding("com.vivo.hiboard", "", wechat, emptyList()))
        assertFalse(isAcceptableLanding("com.vivo.hiboard", shareImg, wechat, listOf(shareImg)))
        assertTrue(isAcceptableLanding(wechat, "", wechat, emptyList()))
        assertTrue(isAcceptableLanding(wechat, splash, wechat, emptyList()))
        assertFalse(isAcceptableLanding(wechat, splash, wechat, listOf(shareImg)))
        assertTrue(isAcceptableLanding(wechat, shareImg, wechat, listOf(shareImg)))
        assertTrue(isAcceptableLanding(wechat, retransmit, wechat, listOf(shareImg, retransmit)))
        assertFalse(isAcceptableLanding(wechat, "", wechat, listOf(shareImg)))
        assertFalse(isAcceptableLanding(wechat, "ShareImgUI", wechat, listOf(shareImg)))
        assertFalse(isAcceptableLanding(wechat, "com.evil.app.ui.tools.ShareImgUI", wechat, listOf(shareImg)))
    }

    @Test
    fun `finishShareResult enforces wire contract, chooser exemption, appfilter and drift fail-closed`() {
        assertEquals(listOf("direct_component", "package", "chooser"), ShareChannel.entries.map { it.wireName })

        val pkgOk = finishShareResult(ShareChannel.PACKAGE, wechat, true, emptyList(), wechat, " $retransmit ")
        assertTrue(pkgOk.getBoolean("shared"))
        assertEquals("package", pkgOk.getString("channel"))
        assertEquals("package", pkgOk.getString("verification_scope"))
        assertEquals(retransmit, pkgOk.getString("landed_activity"))

        val blankAct = finishShareResult(ShareChannel.DIRECT_COMPONENT, wechat, true, emptyList(), wechat, "   ")
        assertEquals("direct_component", blankAct.getString("channel"))
        assertTrue(blankAct.isNull("landed_activity"))

        val actOk = finishShareResult(ShareChannel.DIRECT_COMPONENT, wechat, true, listOf(retransmit), wechat, retransmit)
        assertEquals("activity", actOk.getString("verification_scope"))
        assertEquals(retransmit, actOk.getString("landed_activity"))

        for (fv in listOf(null, false)) {
            val chooser = finishShareResult(ShareChannel.CHOOSER, "", fv, listOf(shareImg), "com.android.intentresolver", "Chooser")
            assertTrue(chooser.getBoolean("shared"))
            assertEquals("chooser", chooser.getString("channel"))
            assertTrue(chooser.isNull("verification_scope"))
            assertTrue(chooser.isNull("landed_activity"))
        }

        val blocker = assertThrows(GatewayError::class.java) {
            finishShareResult(ShareChannel.DIRECT_COMPONENT, wechat, false, listOf(shareImg), "com.vivo.appfilter", "com.vivo.appfilter.InterceptActivity")
        }
        assertEquals(ErrorCode.E_VERIFY_FAIL, blocker.code)
        assertEquals("intent", blocker.channel)
        assertFalse(blocker.retryable)
        assertTrue(blocker.message.orEmpty().contains("3000ms") && blocker.message.orEmpty().contains("ShareImgUI"))
        assertEquals("前台停在系统拦截弹窗（com.vivo.appfilter），立即停下交现场用户处理弹窗，严禁绕过或重试", blocker.fallback)
        assertEquals("com.vivo.appfilter", blocker.extra?.getString("actual_package"))
        assertEquals("activity", blocker.extra?.getString("verification_scope"))

        val generic = assertThrows(GatewayError::class.java) {
            finishShareResult(ShareChannel.PACKAGE, wechat, false, emptyList(), "", null)
        }
        assertEquals("app_launch($wechat) 后按技能包页面地图走 UI 导航", generic.fallback)
        assertTrue(generic.extra?.isNull("actual_package") == true)

        val appfilterDrift = assertThrows(GatewayError::class.java) {
            finishShareResult(ShareChannel.DIRECT_COMPONENT, wechat, true, listOf(shareImg), "com.vivo.appfilter", "com.vivo.appfilter.InterceptActivity")
        }
        assertEquals(ErrorCode.E_VERIFY_FAIL, appfilterDrift.code)
        assertFalse(appfilterDrift.fallback.contains("app_launch"))

        val launcherDrift = assertThrows(GatewayError::class.java) {
            finishShareResult(ShareChannel.PACKAGE, wechat, true, emptyList(), "com.android.launcher", "com.android.launcher.Launcher")
        }
        assertEquals("com.android.launcher", launcherDrift.extra?.getString("actual_package"))
    }

    @Test
    fun `finishIntentSend, expectedIntentLandingActivities, openUri and appLaunch contracts`() {
        assertEquals(listOf(shareImg), expectedIntentLandingActivities(true, shareImg, emptyList()))
        assertEquals(listOf(retransmit), expectedIntentLandingActivities(true, shareImg, listOf(retransmit)))
        assertEquals(listOf(shareImg), expectedIntentLandingActivities(false, shareImg, listOf("com.tencent.mm.Other")))

        val failErr = assertThrows(GatewayError::class.java) {
            finishIntentSend("com.android.settings", false, emptyList(), "com.vivo.safecenter", "改用 app_launch(\"设置\")")
        }
        assertEquals(ErrorCode.E_VERIFY_FAIL, failErr.code)
        assertEquals("com.vivo.safecenter", failErr.extra?.getString("actual_package"))
        assertTrue(failErr.fallback.contains("不要重发同一 Intent") && failErr.fallback.contains("app_launch(\"设置\")"))
        assertEquals(ErrorCode.E_VERIFY_FAIL, assertThrows(GatewayError::class.java) { finishIntentSend(wechat, null) }.code)

        val verified = finishIntentSend(wechat, true, listOf(retransmit))
        assertTrue(verified.getBoolean("sent"))
        assertEquals("activity", verified.getString("verification_scope"))
        assertEquals("verified", verified.getString("verification_status"))

        val unverified = finishIntentSend(null, null)
        assertTrue(unverified.isNull("target_package") && unverified.isNull("verification_scope"))
        assertEquals("dispatched_unverified", unverified.getString("verification_status"))

        assertFalse(SystemTools.SYSTEM_SET_STATE_UI_FALLBACK.contains("open_uri 打开"))
        assertTrue(SystemTools.SYSTEM_SET_STATE_UI_FALLBACK.contains("app_launch"))
        assertTrue(SystemTools.SYSTEM_SET_STATE_UI_FALLBACK.contains("android.settings.SETTINGS"))

        val openErr = openUriVerifyFailError("com.xingin.xhs", "com.vivo.appfilter")
        assertEquals(ErrorCode.E_VERIFY_FAIL, openErr.code)
        assertEquals("com.vivo.appfilter", openErr.extra?.getString("actual_package"))
        assertTrue(openUriVerifyFailError("com.xingin.xhs", "").extra?.isNull("actual_package") == true)

        val launchUnv = SystemTools.buildAppLaunchResult("com.xingin.xhs", false, "com.vivo.appfilter")
        assertFalse(launchUnv.getBoolean("foreground_verified"))
        assertTrue(launchUnv.optString("hint").contains("com.vivo.appfilter"))
        assertFalse(SystemTools.buildAppLaunchResult("com.taobao.taobao", true, "com.taobao.taobao").has("hint"))
    }

    @Test
    fun `IntentSendObservation tracks timeout, hit, no_a11y, interrupt, dispatch failure, release off and concurrency`() {
        val clock = Clock()
        val audit = Audit { folder.root }
        val id = audit.nextId()
        val observed = obs(id, clock)
        var dispatches = 0
        var reads = 0
        val err = assertThrows(GatewayError::class.java) {
            dispatchIntentSend(observed, { dispatches++ }) {
                val ok = pollForegroundLanding(3000, { reads++; isAcceptableLanding("other", "A", "target", emptyList()) }, { clock.now }, clock::sleep, observed)
                finishIntentSend("target", ok)
            }
        }
        val resp = Envelope.err(err, JSONObject(), id)
        audit.write(id, "intent_send", JSONObject(), err.code.name, err.channel, clock.now - 100, observed.auditNote())
        val line = JSONObject(folder.root.listFiles()!!.single().readText().trim())
        val trace = JSONObject(line.getString("note").substringAfter(";r5_observation="))
        assertEquals(1, dispatches); assertEquals(15, reads); assertEquals(List(15) { 200L }, clock.sleeps)
        assertEquals(resp.getString("audit_id"), trace.getString("audit_id"))
        assertEquals("returned", trace.getString("dispatch")); assertEquals("timeout", trace.getString("poll"))
        assertEquals(100L, trace.getLong("poll_start_ms")); assertEquals(3100L, trace.getLong("poll_end_ms"))

        // 正命中提前返回
        val hitClock = Clock(); val hitObs = obs("a-hit", hitClock); var hitReads = 0
        val hitRes = dispatchIntentSend(hitObs, {}) {
            finishIntentSend("target", pollForegroundLanding(3000, { ++hitReads == 3 }, { hitClock.now }, hitClock::sleep, hitObs))
        }
        assertEquals("verified", hitRes.getString("verification_status"))
        assertEquals(listOf(200L, 200L), hitClock.sleeps)
        assertEquals("hit", obsJson(hitObs).getString("poll"))

        // 无无障碍实例
        val noA11yObs = obs("a-absent", Clock())
        assertThrows(GatewayError::class.java) {
            dispatchIntentSend(noA11yObs, {}) {
                finishIntentSend("target", pollForegroundLanding(3000, null, { error("no") }, { error("no") }, noA11yObs))
            }
        }
        assertEquals("no_a11y", obsJson(noA11yObs).getString("poll"))

        // 读取中断 + 分派异常不漏正文
        val intObs = obs("a-int", Clock()); val boom = IllegalStateException("private-ui-marker")
        assertSame(boom, assertThrows(IllegalStateException::class.java) {
            dispatchIntentSend(intObs, {}) { pollForegroundLanding(3000, { throw boom }, { 100L }, {}, intObs); error("no") }
        })
        assertEquals("interrupted", obsJson(intObs).getString("poll"))
        assertFalse(intObs.auditNote().contains("private-ui-marker"))

        listOf(
            GatewayError(ErrorCode.E_NOT_FOUND, "private-1") to "activity_not_found",
            SecurityException("private-2") to "security_exception",
            IllegalArgumentException("private-3") to "exception",
            AssertionError("private-4") to "error",
        ).forEach { (ex, cat) ->
            val o = obs("a-fail", Clock())
            assertSame(ex, assertThrows(Throwable::class.java) { dispatchIntentSend(o, { throw ex }) { error("no") } })
            assertEquals(cat, obsJson(o).getString("dispatch"))
            assertFalse(o.auditNote().contains("private-"))
        }

        // 未触达 / 无目标 / 观测时钟异常不影响业务
        assertEquals("not_entered", obsJson(obs("a-gate", Clock())).getString("dispatch"))
        val noTarget = obs("a-no-target", Clock())
        dispatchIntentSend(noTarget, {}) { noTarget.noTarget(); finishIntentSend(null, null) }
        assertEquals("no_target", obsJson(noTarget).getString("poll"))

        val broken = IntentSendObservation(42, "p", "a-b") { error("clock fail") }
        assertEquals("verified", dispatchIntentSend(broken, {}) {
            finishIntentSend("target", pollForegroundLanding(3000, { true }, { 100L }, {}, broken))
        }.getString("verification_status"))
        assertFalse(obsJson(broken).getBoolean("available"))
        assertEquals("unavailable", obsJson(broken).getString("poll"))

        // release / 非目标工具不求取进程身份
        assertNull(createIntentSendObservation(false, "intent_send", "a", { error("no") }, { error("no") }, { error("no") }))
        assertNull(createIntentSendObservation(true, "foreground_app", "a", { error("no") }, { error("no") }, { error("no") }))
        if (!BuildConfig.DEBUG) assertNull(createIntentSendObservation(BuildConfig.DEBUG, "intent_send", "a", { error("no") }, { error("no") }, { error("no") }))
        assertNull(createIntentSendObservation(true, "intent_send", "a", { error("id fail") }, { "p" }, { 0L }))

        // 并发隔离
        val pool = Executors.newFixedThreadPool(2)
        try {
            val recs = pool.invokeAll((1..2).map { i -> Callable {
                val c = Clock(); val o = IntentSendObservation(42, "process-$i", "a-$i") { c.now }
                dispatchIntentSend(o, {}) { finishIntentSend("target", pollForegroundLanding(3000, { true }, { c.now }, c::sleep, o)) }
                obsJson(o)
            } }).map { it.get() }
            recs.forEachIndexed { idx, r ->
                assertEquals("a-${idx + 1}", r.getString("audit_id"))
                assertEquals("process-${idx + 1}", r.getString("process_instance"))
            }
        } finally { pool.shutdownNow() }
    }
}
