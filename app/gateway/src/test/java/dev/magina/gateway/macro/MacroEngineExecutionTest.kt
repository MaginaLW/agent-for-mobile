package dev.magina.gateway.macro

import dev.magina.gateway.core.Envelope
import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

class MacroEngineExecutionTest {

    private val realCatalog: MacroCatalog by lazy {
        var cursor: File? = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        val dir = generateSequence(cursor) { it.parentFile }
            .flatMap { sequenceOf(File(it, "gateway/src/main/assets/skillpack"), File(it, "app/gateway/src/main/assets/skillpack")) }
            .first(File::isDirectory)
        val macroDir = File(dir, "macros")
        val files = JSONObject(File(macroDir, "index.json").readText()).getJSONArray("files")
        MacroCatalog((0 until files.length()).map { JSONObject(File(macroDir, files.getString(it)).readText()) }) {
            it != null && it.startsWith("com.eg.android.AlipayGphone")
        }
    }

    private fun ctx(app: String, known: Boolean = true) = JSONObject().put("app", app).put("activity", "").put("foreground_known", known)
    private fun ok(data: JSONObject, app: String) = Envelope.ok(data, ctx(app), "a-1")
    private fun err(code: ErrorCode, app: String, channel: String = "a11y", extra: JSONObject? = null) =
        Envelope.err(GatewayError(code, "fail:$code", channel = channel, extra = extra), ctx(app), "a-err")
    private fun snap(app: String, text: String = "内容", blocking: Boolean = false, count: Int = 1, extraEl: JSONObject? = null): JSONObject {
        val els = JSONArray()
        if (extraEl != null) els.put(extraEl)
        if (count > 0) els.put(JSONObject().put("ref", "e1").put("text", text).put("desc", ""))
        return ok(JSONObject().put("blocking_overlay", blocking).put("count", count).put("elements", els), app)
    }
    private fun matches(app: String, vararg refs: String) =
        ok(JSONObject().put("matches", JSONArray().apply { refs.forEach { put(JSONObject().put("ref", it)) } }), app)
    private fun JSONObject.strList(key: String) = getJSONArray(key).let { arr -> (0 until arr.length()).map { arr.getString(it) } }

    private fun runMacro(
        name: String,
        params: JSONObject = JSONObject(),
        catalog: MacroCatalog = realCatalog,
        loginKeywords: List<String> = listOf("登录", "请先登录"),
        dispatcher: (String, JSONObject) -> JSONObject,
    ): Pair<JSONObject, List<Pair<String, JSONObject>>> {
        val calls = mutableListOf<Pair<String, JSONObject>>()
        val engine = MacroEngine(catalog, { false }, { loginKeywords }) { t, a ->
            calls.add(t to a)
            dispatcher(t, a)
        }
        return engine.run(JSONObject().put("name", name).put("params", params)) to calls
    }

    private fun assertSafetyTerminal(expectedCode: ErrorCode, expectedStep: String, block: () -> Unit) {
        try {
            block()
            fail("预期安全终态 $expectedCode 必须抛 GatewayError")
        } catch (e: GatewayError) {
            assertEquals(expectedCode, e.code)
            assertFalse(e.retryable)
            assertEquals(false, e.extra?.getBoolean("handoff_allowed"))
            assertEquals(expectedStep, e.extra?.getString("failed_step"))
        }
    }

    @Test
    fun `deeplink search macros encode Chinese keywords, handle handoff_if_foreground_is, verify fail, blocker, login wall, and E_BLOCKED`() {
        // 1) xhs_search_prepare happy path + optional check_all_tab skip
        val (xhsRes, xhsCalls) = runMacro("xhs_search_prepare", JSONObject().put("keyword", "东京三日游")) { t, _ ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "open_uri" -> ok(JSONObject().put("opened", true).put("foreground_verified", true), "com.xingin.xhs")
                "wait_for" -> ok(JSONObject().put("satisfied", true), "com.xingin.xhs")
                "ui_find" -> err(ErrorCode.E_NOT_FOUND, "com.xingin.xhs")
                "ui_snapshot" -> snap("com.xingin.xhs", "东京三日游攻略", count = 2)
                else -> error("unexpected: $t")
            }
        }
        assertEquals("completed", xhsRes.getString("status"))
        assertEquals(listOf("check_all_tab"), xhsRes.strList("skipped_steps"))
        assertEquals("xhsdiscover://search/result?keyword=%E4%B8%9C%E4%BA%AC%E4%B8%89%E6%97%A5%E6%B8%B8", xhsCalls[1].second.getString("uri"))
        assertEquals(2, xhsRes.getJSONObject("final_snapshot").getInt("count"))

        // 2) taobao_search_prepare happy path + optional idle timeout skip
        val (tbRes, tbCalls) = runMacro("taobao_search_prepare", JSONObject().put("keyword", "无线鼠标")) { t, a ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "open_uri" -> ok(JSONObject().put("opened", true), "com.taobao.taobao")
                "wait_for" -> if (a.optString("condition") == "app_foreground") ok(JSONObject().put("met", true), "com.taobao.taobao")
                else err(ErrorCode.E_TIMEOUT, "com.taobao.taobao", "a11y", JSONObject().put("condition", "idle").put("timeout_kind", "condition_timeout"))
                "ui_snapshot" -> snap("com.taobao.taobao", "无线鼠标 静音办公", count = 2)
                else -> error("unexpected: $t")
            }
        }
        assertEquals("completed", tbRes.getString("status"))
        assertEquals(listOf("wait_results_settle"), tbRes.strList("skipped_steps"))
        assertEquals("taobao://s.taobao.com?q=%E6%97%A0%E7%BA%BF%E9%BC%A0%E6%A0%87", tbCalls[1].second.getString("uri"))

        // 3) handoff_if_foreground_is for both xhs & taobao
        for ((macroId, pkg) in listOf("xhs_search_prepare" to "com.xingin.xhs", "taobao_search_prepare" to "com.taobao.taobao")) {
            val (res, calls) = runMacro(macroId, JSONObject().put("keyword", "测试")) { _, _ -> ok(JSONObject().put("package", pkg), pkg) }
            assertEquals("handoff_required", res.getString("status"))
            assertEquals("HANDOFF_PRECONDITION", res.getString("failure_code"))
            assertFalse(res.getBoolean("blocker_detected"))
            assertEquals(listOf("foreground_app"), calls.map { it.first })
        }

        // 4) appfilter blocker & E_VERIFY_FAIL handoff & LOGIN_WALL
        val (blkRes, _) = runMacro("xhs_search_prepare", JSONObject().put("keyword", "测试")) { t, _ ->
            if (t == "foreground_app") ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
            else err(ErrorCode.E_VERIFY_FAIL, "com.vivo.appfilter", extra = JSONObject().put("actual_package", "com.vivo.appfilter"))
        }
        assertEquals("handoff_required", blkRes.getString("status"))
        assertTrue(blkRes.getBoolean("blocker_detected"))

        val (vfRes, _) = runMacro("taobao_search_prepare", JSONObject().put("keyword", "耳机")) { t, _ ->
            if (t == "foreground_app") ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
            else err(ErrorCode.E_VERIFY_FAIL, "com.android.launcher", "intent", JSONObject().put("actual_package", "com.android.launcher"))
        }
        assertEquals("E_VERIFY_FAIL", vfRes.getString("failure_code"))
        assertTrue(vfRes.getBoolean("handoff_allowed"))
        assertFalse(vfRes.getBoolean("blocker_detected"))

        val (loginRes, _) = runMacro("taobao_search_prepare", JSONObject().put("keyword", "耳机"), loginKeywords = listOf("请先登录")) { t, _ ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "ui_snapshot" -> snap("com.taobao.taobao", "请先登录后查看商品")
                else -> ok(JSONObject().put("met", true), "com.taobao.taobao")
            }
        }
        assertEquals("LOGIN_WALL", loginRes.getString("failure_code"))
        assertTrue(loginRes.getBoolean("blocker_detected"))

        // 5) All 5 safety terminal codes abort immediately with handoff_allowed=false
        val terminalCodes = listOf(ErrorCode.E_BLOCKED, ErrorCode.E_CONFIRM_TIMEOUT, ErrorCode.E_STALE_REF, ErrorCode.E_CONFIRM_REQUIRED, ErrorCode.E_PERM_MISSING)
        assertEquals(MacroContract.SAFETY_TERMINAL_ERROR_CODES, terminalCodes.map { it.name }.toSet())
        for (code in terminalCodes) {
            val seen = mutableListOf<String>()
            assertSafetyTerminal(code, "open_search_deeplink") {
                runMacro("xhs_search_prepare", JSONObject().put("keyword", "东京")) { t, _ ->
                    seen.add(t)
                    if (t == "foreground_app") ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                    else err(code, "com.android.launcher", "safety")
                }
            }
            assertEquals(listOf("foreground_app", "open_uri"), seen)
        }
    }

    @Test
    fun `readonly prepare macros dispatch ToolCatalog-aligned args and hand off on blocker or login wall`() {
        val targets = listOf(
            Triple("taobao_readonly_prepare", "淘宝", "com.taobao.taobao"),
            Triple("wechat_readonly_prepare", "微信", "com.tencent.mm"),
            Triple("jd_readonly_prepare", "京东", "com.jingdong.app.mall"),
            Triple("bili_readonly_prepare", "哔哩哔哩", "tv.danmaku.bili"),
            Triple("gallery_readonly_prepare", "相册", "com.vivo.gallery"),
            Triple("clock_readonly_prepare", "闹钟时钟", "com.android.BBKClock"),
            Triple("calendar_readonly_prepare", "日历", "com.bbk.calendar"),
            Triple("notes_readonly_prepare", "原子笔记", "com.android.notes"),
            Triple("filemanager_readonly_prepare", "文件管理", "com.android.filemanager"),
            Triple("calculator_readonly_prepare", "计算器", "com.android.bbkcalculator"),
            Triple("weather_readonly_prepare", "天气", "com.vivo.weather"),
            Triple("recorder_readonly_prepare", "录音机", "com.android.bbksoundrecorder"),
            Triple("browser_readonly_prepare", "浏览器", "com.vivo.browser"),
            Triple("music_readonly_prepare", "音乐", "com.android.bbkmusic"),
        )
        for ((macroId, alias, pkg) in targets) {
            val (res, calls) = runMacro(macroId, loginKeywords = listOf("请先登录")) { t, _ ->
                when (t) {
                    "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                    "app_launch", "wait_for" -> ok(JSONObject().put("met", true), pkg)
                    "ui_snapshot" -> snap(pkg, "公开内容", extraEl = JSONObject().put("ref", "e0").put("text", "登录").put("desc", ""))
                    else -> error("unexpected: $t")
                }
            }
            assertEquals("$macroId 应完成", "completed", res.getString("status"))
            assertEquals(5, res.getInt("steps_executed"))
            assertEquals(listOf("foreground_app", "app_launch", "wait_for", "wait_for", "ui_snapshot"), calls.map { it.first })
            assertEquals(alias, calls[1].second.getString("name"))
            assertFalse(calls[1].second.has("app"))
            assertEquals(pkg, calls[2].second.getString("package"))
        }

        // SYSTEM_BLOCKER + LOGIN_WALL on readonly prepare
        val (sysBlk, _) = runMacro("taobao_readonly_prepare") { _, _ -> ok(JSONObject().put("package", "com.vivo.appfilter"), "com.vivo.appfilter") }
        assertEquals("SYSTEM_BLOCKER", sysBlk.getString("failure_code"))
        assertTrue(sysBlk.getBoolean("blocker_detected"))

        val (loginBlk, _) = runMacro("bili_readonly_prepare", loginKeywords = listOf("请先登录")) { t, _ ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "ui_snapshot" -> snap("tv.danmaku.bili", "请先登录后继续观看")
                else -> ok(JSONObject(), "tv.danmaku.bili")
            }
        }
        assertEquals("LOGIN_WALL", loginBlk.getString("failure_code"))
    }

    @Test
    fun `save_ref clears across mutations, skip_if_ref_missing handles absent or ambiguous matches, and never swallows safety errors`() {
        assertTrue("ui_action" in MacroContract.MUTATING_STEP_TOOLS)
        // 1) Mutating step clears saved_ref -> E_STALE_REF; invalid params -> E_INVALID_ARG
        val reuseCatalog = MacroCatalog(
            listOf(
                JSONObject(
                    """{"id":"click_reuse","version":1,"app":"小红书","expect_package":"com.xingin.xhs","description":"t","readonly":true,"verified":"","params":{"q":{"type":"string","required":true,"min_length":1,"max_length":10}},"steps":[{"id":"f","tool":"ui_find","args":{"text":"{{q}}"},"save_ref":"target"},{"id":"c1","tool":"ui_action","args":{"ref":"{{ref:target}}","action":"click"}},{"id":"c2","tool":"ui_action","args":{"ref":"{{ref:target}}","action":"click"}}]}""",
                ),
            ),
        ) { false }
        try {
            runMacro("click_reuse", JSONObject().put("q", "搜索"), catalog = reuseCatalog) { t, _ ->
                if (t == "ui_find") matches("com.xingin.xhs", "e-9") else ok(JSONObject().put("done", true), "com.xingin.xhs")
            }
            fail("跨写动作复用旧 ref 必须抛 E_STALE_REF")
        } catch (e: GatewayError) {
            assertEquals(ErrorCode.E_STALE_REF, e.code)
        }
        for (bad in listOf(
            JSONObject().put("name", "click_reuse"),
            JSONObject().put("name", "click_reuse").put("params", JSONObject().put("q", "12345678901")),
            JSONObject().put("name", "click_reuse").put("params", JSONObject().put("q", "ok").put("extra", "bad")),
        )) {
            try {
                MacroEngine(reuseCatalog, { false }, { emptyList() }) { _, _ -> error("should not run") }.run(bad)
                fail("非法参数应抛 E_INVALID_ARG")
            } catch (e: GatewayError) {
                assertEquals(ErrorCode.E_INVALID_ARG, e.code)
            }
        }

        // 2) bili_readonly_feed_prepare: unique click / absent skip / ambiguous multi-match skip / blocking_overlay / safety terminal
        fun runBiliFeed(findResult: () -> JSONObject, blocking: Boolean = false) = runMacro("bili_readonly_feed_prepare") { t, _ ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "app_launch", "wait_for" -> ok(JSONObject().put("met", true), "tv.danmaku.bili")
                "ui_find" -> findResult()
                "ui_action" -> ok(JSONObject().put("clicked", true), "tv.danmaku.bili")
                "ui_snapshot" -> snap("tv.danmaku.bili", "视频", blocking = blocking)
                else -> error("unexpected: $t")
            }
        }
        val (bfClick, bfClickCalls) = runBiliFeed({ matches("tv.danmaku.bili", "e-dismiss") })
        assertEquals("completed", bfClick.getString("status"))
        assertEquals("e-dismiss", bfClickCalls.first { it.first == "ui_action" }.second.getString("ref"))
        val (bfAbsent, bfAbsentCalls) = runBiliFeed({ err(ErrorCode.E_NOT_FOUND, "tv.danmaku.bili") })
        assertFalse(bfAbsentCalls.any { it.first == "ui_action" })
        assertEquals(listOf("find_dismiss_push_prompt", "dismiss_push_prompt"), bfAbsent.strList("skipped_steps"))
        val (bfMulti, bfMultiCalls) = runBiliFeed({ matches("tv.danmaku.bili", "e-1", "e-2") })
        assertFalse(bfMultiCalls.any { it.first == "ui_action" })
        assertEquals(listOf("dismiss_push_prompt"), bfMulti.strList("skipped_steps"))
        val (bfOverlay, _) = runBiliFeed({ matches("tv.danmaku.bili", "e-dismiss") }, blocking = true)
        assertEquals("BLOCKING_OVERLAY", bfOverlay.getString("failure_code"))

        for (code in listOf(ErrorCode.E_STALE_REF, ErrorCode.E_BLOCKED, ErrorCode.E_CONFIRM_REQUIRED, ErrorCode.E_CONFIRM_TIMEOUT, ErrorCode.E_PERM_MISSING)) {
            assertSafetyTerminal(code, "dismiss_push_prompt") {
                runMacro("bili_readonly_feed_prepare") { t, _ ->
                    when (t) {
                        "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                        "app_launch", "wait_for" -> ok(JSONObject().put("met", true), "tv.danmaku.bili")
                        "ui_find" -> matches("tv.danmaku.bili", "e-dismiss")
                        "ui_action" -> err(code, "tv.danmaku.bili", "safety")
                        else -> error("安全终态后不得继续执行: $t")
                    }
                }
            }
        }

        // 3) taobao_orders_prepare: full 2-click navigation + skip second click when orders missing/ambiguous
        fun runOrders(ordersFound: Int) = runMacro("taobao_orders_prepare") { t, a ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "app_launch", "wait_for" -> ok(JSONObject().put("met", true), "com.taobao.taobao")
                "ui_find" -> when (a.optString("desc")) {
                    "我的淘宝" -> matches("com.taobao.taobao", "e-my")
                    "我的订单" -> when (ordersFound) {
                        1 -> matches("com.taobao.taobao", "e-orders")
                        2 -> matches("com.taobao.taobao", "e-o1", "e-o2")
                        else -> err(ErrorCode.E_NOT_FOUND, "com.taobao.taobao")
                    }
                    else -> error("unexpected ui_find: $a")
                }
                "ui_action" -> ok(JSONObject().put("clicked", true), "com.taobao.taobao")
                "ui_snapshot" -> snap("com.taobao.taobao", "全部订单")
                else -> error("unexpected: $t")
            }
        }
        val (ordOk, ordOkCalls) = runOrders(1)
        assertEquals("completed", ordOk.getString("status"))
        assertEquals(listOf("e-my", "e-orders"), ordOkCalls.filter { it.first == "ui_action" }.map { it.second.getString("ref") })
        val (ordMiss, ordMissCalls) = runOrders(0)
        assertEquals(listOf("find_all_orders", "open_all_orders"), ordMiss.strList("skipped_steps"))
        assertEquals(listOf("e-my"), ordMissCalls.filter { it.first == "ui_action" }.map { it.second.getString("ref") })
        val (ordMulti, _) = runOrders(2)
        assertEquals(listOf("open_all_orders"), ordMulti.strList("skipped_steps"))
    }

    @Test
    fun `optional wait_for skips condition_timeout only and rejects vision_error, missing timeout_kind, non-a11y, and safety terminal`() {
        val idleStep = MacroStepSpec("w_idle", "wait_for", JSONObject().put("condition", "idle").put("timeout_ms", 1000), optional = true)
        val textStep = MacroStepSpec("w_text", "wait_for", JSONObject().put("condition", "text_appears").put("text", "暂不开启"), optional = true)
        val fgStep = MacroStepSpec("w_fg", "wait_for", JSONObject().put("condition", "app_foreground").put("package", "tv.danmaku.bili"), optional = true)
        val findStep = MacroStepSpec("f_btn", "ui_find", JSONObject().put("text", "暂不开启"), optional = true)
        val condExtra = JSONObject().put("condition", "idle").put("timeout_kind", "condition_timeout")

        assertTrue(canSkipOptionalFailure(idleStep, ErrorCode.E_TIMEOUT.name, "a11y", condExtra))
        assertTrue(canSkipOptionalFailure(textStep, ErrorCode.E_TIMEOUT.name, "a11y", condExtra))
        assertTrue(canSkipOptionalFailure(findStep, ErrorCode.E_NOT_FOUND.name, "a11y", null))
        assertFalse(canSkipOptionalFailure(idleStep.copy(optional = false), ErrorCode.E_TIMEOUT.name, "a11y", condExtra))
        assertFalse(canSkipOptionalFailure(textStep, ErrorCode.E_TIMEOUT.name, "a11y", JSONObject().put("timeout_kind", "vision_error")))
        assertFalse(canSkipOptionalFailure(idleStep, ErrorCode.E_TIMEOUT.name, "a11y", JSONObject().put("condition", "idle")))
        assertFalse(canSkipOptionalFailure(idleStep, ErrorCode.E_TIMEOUT.name, "macro", condExtra))
        assertFalse(canSkipOptionalFailure(fgStep, ErrorCode.E_TIMEOUT.name, "a11y", condExtra))
        for (c in MacroContract.SAFETY_TERMINAL_ERROR_CODES) assertFalse(canSkipOptionalFailure(idleStep, c, "a11y", condExtra))

        // End-to-end: bili_readonly_feed_prepare skips both idle condition_timeouts, aborts on E_BLOCKED
        val (res, _) = runMacro("bili_readonly_feed_prepare") { t, a ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "app_launch" -> ok(JSONObject().put("launched", true), "tv.danmaku.bili")
                "wait_for" -> if (a.optString("condition") == "app_foreground") ok(JSONObject().put("met", true), "tv.danmaku.bili")
                else err(ErrorCode.E_TIMEOUT, "tv.danmaku.bili", "a11y", condExtra)
                "ui_find" -> matches("tv.danmaku.bili", "e-dismiss")
                "ui_action" -> ok(JSONObject().put("clicked", true), "tv.danmaku.bili")
                "ui_snapshot" -> snap("tv.danmaku.bili", "ok")
                else -> error("unexpected: $t")
            }
        }
        assertEquals("completed", res.getString("status"))
        assertEquals(listOf("wait_bili_settle", "wait_after_dismiss_settle"), res.strList("skipped_steps"))

        // Non-skippable text_appears errors -> handoff_required
        val inlineCatalog = MacroCatalog(
            listOf(
                JSONObject(
                    """{"id":"opt_ta","version":1,"app":"t","expect_package":"tv.danmaku.bili","description":"t","readonly":true,"verified":"","params":{},"steps":[{"id":"obs","tool":"wait_for","args":{"condition":"text_appears","text":"暂不开启","timeout_ms":1500},"optional":true},{"id":"snap","tool":"ui_snapshot","args":{"scope":"full"},"capture_as_final_snapshot":true}]}""",
                ),
            ),
        ) { false }
        for (gwErr in listOf(
            GatewayError(ErrorCode.E_TIMEOUT, "v", channel = "a11y", extra = JSONObject().put("timeout_kind", "vision_error")),
            GatewayError(ErrorCode.E_TIMEOUT, "m", channel = "a11y", extra = JSONObject().put("condition", "text_appears")),
            GatewayError(ErrorCode.E_TIMEOUT, "c", channel = "vision", extra = JSONObject().put("timeout_kind", "condition_timeout")),
        )) {
            val (hRes, _) = runMacro("opt_ta", catalog = inlineCatalog) { _, _ -> Envelope.err(gwErr, ctx("tv.danmaku.bili"), "e") }
            assertEquals("handoff_required", hRes.getString("status"))
            assertEquals("obs", hRes.getString("failed_step"))
        }

        assertSafetyTerminal(ErrorCode.E_BLOCKED, "wait_bili_settle") {
            runMacro("bili_readonly_feed_prepare") { t, a ->
                when (t) {
                    "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                    "app_launch" -> ok(JSONObject(), "tv.danmaku.bili")
                    "wait_for" -> if (a.optString("condition") == "app_foreground") ok(JSONObject(), "tv.danmaku.bili")
                    else err(ErrorCode.E_BLOCKED, "com.eg.android.AlipayGphone", "safety")
                    else -> error("unexpected: $t")
                }
            }
        }
    }

    @Test
    fun `bili_search_prepare executes full search chain, skips aux steps, hands off on missing core controls, and fails closed on ambiguous input`() {
        val biliLogin = listOf("手机号登录", "扫码登录", "一键登录", "请先登录", "登录后即可")
        fun runBiliSearch(
            keyword: String = "降噪耳机",
            idleTimeout: Boolean = false,
            missPush: Boolean = false,
            missStep: String? = null,
            ambigInput: Boolean = false,
            blockOnType: Boolean = false,
            loginWall: Boolean = false,
        ) = runMacro("bili_search_prepare", JSONObject().put("keyword", keyword), loginKeywords = biliLogin) { t, a ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "app_launch" -> ok(JSONObject().put("launched", true), "tv.danmaku.bili")
                "wait_for" -> if (idleTimeout && a.optString("condition") == "idle") {
                    err(ErrorCode.E_TIMEOUT, "tv.danmaku.bili", "a11y", JSONObject().put("condition", "idle").put("timeout_kind", "condition_timeout"))
                } else ok(JSONObject().put("met", true), "tv.danmaku.bili")
                "ui_find" -> when {
                    a.optString("text") == "暂不开启" -> if (missPush) err(ErrorCode.E_NOT_FOUND, "tv.danmaku.bili") else matches("tv.danmaku.bili", "e-dismiss")
                    a.optString("text") == "Search Icon" -> if (missStep == "find_search_entry") err(ErrorCode.E_NOT_FOUND, "tv.danmaku.bili") else matches("tv.danmaku.bili", "e-entry")
                    a.optString("role") == "input" -> when {
                        missStep == "find_search_input" -> err(ErrorCode.E_NOT_FOUND, "tv.danmaku.bili")
                        ambigInput -> matches("tv.danmaku.bili", "e-in-1", "e-in-2")
                        else -> matches("tv.danmaku.bili", "e-input")
                    }
                    a.optString("text") == "搜索" -> if (missStep == "find_search_submit") err(ErrorCode.E_NOT_FOUND, "tv.danmaku.bili") else matches("tv.danmaku.bili", "e-submit")
                    else -> error("unexpected ui_find: $a")
                }
                "ui_action" -> ok(JSONObject().put("clicked", true), "tv.danmaku.bili")
                "type_text" -> if (blockOnType) err(ErrorCode.E_BLOCKED, "com.eg.android.AlipayGphone", "safety")
                else ok(JSONObject().put("committed", true).put("verified", true).put("readback", a.getString("text")), "tv.danmaku.bili")
                "ui_snapshot" -> snap(
                    "tv.danmaku.bili",
                    if (loginWall) "请先登录后查看更多" else "降噪耳机横评",
                    extraEl = JSONObject().put("ref", "e0").put("text", "登录").put("desc", ""),
                )
                else -> error("unexpected: $t")
            }
        }

        // 1) Happy path
        val (happy, happyCalls) = runBiliSearch()
        assertEquals("completed", happy.getString("status"))
        assertEquals(16, happy.getInt("steps_executed"))
        assertEquals(listOf("e-dismiss", "e-entry", "e-submit"), happyCalls.filter { it.first == "ui_action" }.map { it.second.getString("ref") })
        val typeArgs = happyCalls.single { it.first == "type_text" }.second
        assertEquals("e-input", typeArgs.getString("ref"))
        assertEquals("降噪耳机", typeArgs.getString("text"))
        assertEquals("replace", typeArgs.getString("mode"))

        // 2) Aux skip (push absent + idle timeouts) -> core 6 steps still run
        val (auxRes, auxCalls) = runBiliSearch(idleTimeout = true, missPush = true)
        assertEquals("completed", auxRes.getString("status"))
        assertEquals(listOf("e-entry", "e-submit"), auxCalls.filter { it.first == "ui_action" }.map { it.second.getString("ref") })
        assertEquals(6, auxRes.strList("skipped_steps").size)

        // 3) Missing any required core step -> handoff_required(handoff_allowed=true)
        for (reqStep in listOf("find_search_entry", "find_search_input", "find_search_submit")) {
            val (missRes, _) = runBiliSearch(missPush = true, missStep = reqStep)
            assertEquals("handoff_required", missRes.getString("status"))
            assertTrue(missRes.getBoolean("handoff_allowed"))
            assertEquals(reqStep, missRes.getString("failed_step"))
            assertEquals("E_NOT_FOUND", missRes.getString("failure_code"))
        }

        // 4) Ambiguous search_input -> E_STALE_REF
        try {
            runBiliSearch(missPush = true, ambigInput = true)
            fail("多候选 search_input 应抛 E_STALE_REF")
        } catch (e: GatewayError) {
            assertEquals(ErrorCode.E_STALE_REF, e.code)
        }

        // 5) LOGIN_WALL & E_BLOCKED on type_text & invalid keyword
        val (lwRes, _) = runBiliSearch(missPush = true, loginWall = true)
        assertEquals("LOGIN_WALL", lwRes.getString("failure_code"))
        assertSafetyTerminal(ErrorCode.E_BLOCKED, "type_search_keyword") { runBiliSearch(missPush = true, blockOnType = true) }
        for (badKw in listOf<String?>(null, "   ", "a".repeat(65))) {
            try {
                val p = JSONObject().apply { if (badKw != null) put("keyword", badKw) }
                runMacro("bili_search_prepare", p) { _, _ -> error("should not run") }
                fail("非法 keyword 应抛 E_INVALID_ARG")
            } catch (e: GatewayError) {
                assertEquals(ErrorCode.E_INVALID_ARG, e.code)
            }
        }
    }

    @Test
    fun `settings_state, notifications_digest, and douyin_readonly_prepare execute specialized contracts`() {
        // 1) settings_state_readonly_check
        val (stOk, stCalls) = runMacro("settings_state_readonly_check", JSONObject().put("key", "bluetooth")) { t, a ->
            assertEquals("system_get_state", t)
            ok(JSONObject().put("value", "on").put("source", "BluetoothAdapter.isEnabled").put("key", a.getString("key")), "com.android.launcher")
        }
        assertEquals("completed", stOk.getString("status"))
        assertEquals("on", stOk.getJSONObject("final_snapshot").getString("value"))
        assertEquals(listOf("system_get_state"), stCalls.map { it.first })
        val (stBad, _) = runMacro("settings_state_readonly_check", JSONObject().put("key", "unknown")) { _, _ ->
            err(ErrorCode.E_UNSUPPORTED_KEY, "com.android.launcher")
        }
        assertEquals("E_UNSUPPORTED_KEY", stBad.getString("failure_code"))

        // 2) notifications_readonly_digest (R-only + E_PERM_MISSING / E_BLOCKED safety terminal)
        assertTrue("notifications_list" in MacroContract.ALLOWED_STEP_TOOLS && "notifications_list" !in MacroContract.MUTATING_STEP_TOOLS)
        val (nfOk, nfCalls) = runMacro("notifications_readonly_digest") { t, a ->
            assertEquals("notifications_list", t)
            ok(JSONObject().put("count", 1).put("channel_state", "connected").put("limit", a.getInt("limit")), "com.android.launcher")
        }
        assertEquals("completed", nfOk.getString("status"))
        assertEquals(20, nfCalls[0].second.getInt("limit"))
        for (code in listOf(ErrorCode.E_PERM_MISSING, ErrorCode.E_BLOCKED)) {
            assertSafetyTerminal(code, "read_notifications_snapshot") {
                runMacro("notifications_readonly_digest") { _, _ -> err(code, "com.android.launcher", "notif") }
            }
        }

        // 3) douyin_readonly_prepare: no wait_for(idle), ignores bare "登录", skips absent notice, catches login wall
        val dyKeywords = listOf("手机号登录", "验证码登录", "一键登录", "请先登录", "登录后查看更多", "扫码登录")
        val (dyOk, dyCalls) = runMacro("douyin_readonly_prepare", loginKeywords = dyKeywords) { t, _ ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "app_launch", "wait_for" -> ok(JSONObject().put("met", true), "com.ss.android.ugc.aweme")
                "ui_find" -> matches("com.ss.android.ugc.aweme", "e-notice")
                "ui_action" -> ok(JSONObject().put("clicked", true), "com.ss.android.ugc.aweme")
                "ui_snapshot" -> snap("com.ss.android.ugc.aweme", "公开推荐视频", extraEl = JSONObject().put("ref", "e0").put("text", "登录").put("desc", ""))
                else -> error("unexpected: $t")
            }
        }
        assertEquals("completed", dyOk.getString("status"))
        assertEquals(listOf("foreground_app", "app_launch", "wait_for", "ui_find", "ui_action", "ui_snapshot"), dyCalls.map { it.first })
        val (dySkip, dySkipCalls) = runMacro("douyin_readonly_prepare", loginKeywords = dyKeywords) { t, _ ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "app_launch", "wait_for" -> ok(JSONObject().put("met", true), "com.ss.android.ugc.aweme")
                "ui_find" -> err(ErrorCode.E_NOT_FOUND, "com.ss.android.ugc.aweme")
                "ui_snapshot" -> snap("com.ss.android.ugc.aweme", "推荐")
                else -> error("unexpected: $t")
            }
        }
        assertFalse(dySkipCalls.any { it.first == "ui_action" })
        assertEquals(listOf("find_dismiss_notice", "dismiss_notice"), dySkip.strList("skipped_steps"))
        val (dyLogin, _) = runMacro("douyin_readonly_prepare", loginKeywords = dyKeywords) { t, _ ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "app_launch", "wait_for" -> ok(JSONObject().put("met", true), "com.ss.android.ugc.aweme")
                "ui_find" -> err(ErrorCode.E_NOT_FOUND, "com.ss.android.ugc.aweme")
                "ui_snapshot" -> snap("com.ss.android.ugc.aweme", "手机号登录查看更多内容")
                else -> error("unexpected: $t")
            }
        }
        assertEquals("LOGIN_WALL", dyLogin.getString("failure_code"))
    }

    @Test
    fun `app_readonly_prepare binds registered targets statically and fails closed on blocked, settings, unregistered, or blocker drift`() {
        var cursor: File? = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        val dir = generateSequence(cursor) { it.parentFile }
            .flatMap { sequenceOf(File(it, "gateway/src/main/assets/skillpack"), File(it, "app/gateway/src/main/assets/skillpack")) }
            .first(File::isDirectory)
        val pack = dev.magina.gateway.core.SkillPack(
            JSONObject(File(dir, "apps.json").readText()),
            JSONObject(File(dir, "deeplinks.json").readText()),
            JSONObject(File(dir, "safety.json").readText()),
        )
        val macroDir = File(dir, "macros")
        val files = JSONObject(File(macroDir, "index.json").readText()).getJSONArray("files")
        val catalog = MacroCatalog(
            (0 until files.length()).map { JSONObject(File(macroDir, files.getString(it)).readText()) },
            pack::isBlockedApp,
            pack.appAliases,
        )
        val condExtra = JSONObject().put("condition", "idle").put("timeout_kind", "condition_timeout")

        fun runGeneric(
            params: JSONObject,
            loginKeywords: List<String> = listOf("请先登录"),
            dispatcher: (String, JSONObject) -> JSONObject,
        ): Pair<JSONObject, List<Pair<String, JSONObject>>> {
            val calls = mutableListOf<Pair<String, JSONObject>>()
            val engine = MacroEngine(catalog, pack::isBlockedApp, { loginKeywords }) { t, a ->
                calls.add(t to a)
                dispatcher(t, a)
            }
            return engine.run(JSONObject().put("name", MacroCatalog.GENERIC_READONLY_PREPARE_ID).put("params", params)) to calls
        }

        // 1) Happy path by alias ("网易云音乐") and by package ("com.youku.phone") with optional idle skip
        val (musicRes, musicCalls) = runGeneric(JSONObject().put("app", "网易云音乐")) { t, _ ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "app_launch", "wait_for" -> ok(JSONObject().put("met", true), "com.netease.cloudmusic")
                "ui_snapshot" -> snap("com.netease.cloudmusic", "每日推荐歌单")
                else -> error("unexpected: $t")
            }
        }
        assertEquals("completed", musicRes.getString("status"))
        assertEquals("com.netease.cloudmusic", musicRes.getString("expect_package"))
        assertEquals("网易云音乐", musicCalls[1].second.getString("name"))
        assertEquals("com.netease.cloudmusic", musicCalls[2].second.getString("package"))

        val (youkuRes, youkuCalls) = runGeneric(JSONObject().put("app", "com.youku.phone")) { t, a ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "app_launch" -> ok(JSONObject().put("launched", true), "com.youku.phone")
                "wait_for" -> if (a.optString("condition") == "app_foreground") ok(JSONObject().put("met", true), "com.youku.phone")
                else err(ErrorCode.E_TIMEOUT, "com.youku.phone", "a11y", condExtra)
                "ui_snapshot" -> snap("com.youku.phone", "公开热播剧")
                else -> error("unexpected: $t")
            }
        }
        assertEquals("completed", youkuRes.getString("status"))
        assertEquals(listOf("wait_app_settle"), youkuRes.strList("skipped_steps"))
        assertEquals("优酷视频", youkuCalls[1].second.getString("name"))

        // 2) Blocked apps + Settings must fail closed with E_BLOCKED
        for (blockedTarget in listOf(
            "支付宝",
            "com.eg.android.AlipayGphone",
            "com.google.android.apps.authenticator2",
            "com.v2ray.ang",
            "com.netease.uuremote",
            "com.vivo.remotecontrol",
            "com.valvesoftware.android.steam.community",
            "设置",
            "com.android.settings",
        )) {
            try {
                runGeneric(JSONObject().put("app", blockedTarget)) { _, _ -> error("should not dispatch $blockedTarget") }
                fail("黑名单/设置 $blockedTarget 必须抛 E_BLOCKED")
            } catch (e: GatewayError) {
                assertEquals(ErrorCode.E_BLOCKED, e.code)
            }
        }

        // 3) Unregistered apps and missing/extra params must throw E_INVALID_ARG
        for (badParams in listOf(
            JSONObject(),
            JSONObject().put("app", "com.tencent.mobileqq"),
            JSONObject().put("app", "不存在的应用"),
            JSONObject().put("app", "网易云音乐").put("extra", "bad"),
        )) {
            try {
                runGeneric(badParams) { _, _ -> error("should not dispatch $badParams") }
                fail("非法参数 $badParams 必须抛 E_INVALID_ARG")
            } catch (e: GatewayError) {
                assertEquals(ErrorCode.E_INVALID_ARG, e.code)
            }
        }

        // 4) Optional wait_for(idle) timeout when foreground drifted to com.vivo.appfilter must hand off, not skip
        val (appFilterRes, appFilterCalls) = runGeneric(JSONObject().put("app", "网易云音乐")) { t, a ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "app_launch" -> ok(JSONObject().put("launched", true), "com.netease.cloudmusic")
                "wait_for" -> if (a.optString("condition") == "app_foreground") ok(JSONObject().put("met", true), "com.netease.cloudmusic")
                else err(ErrorCode.E_TIMEOUT, "com.vivo.appfilter", "a11y", condExtra)
                else -> error("拦截后不得继续：$t")
            }
        }
        assertEquals("handoff_required", appFilterRes.getString("status"))
        assertTrue(appFilterRes.getBoolean("blocker_detected"))
        assertEquals("wait_app_settle", appFilterRes.getString("failed_step"))
        assertFalse(appFilterCalls.any { it.first == "ui_snapshot" })

        // 5) Optional wait_for(idle) timeout when foreground drifted to blocked package must abort with E_BLOCKED safety terminal
        assertSafetyTerminal(ErrorCode.E_BLOCKED, "wait_app_settle") {
            runGeneric(JSONObject().put("app", "网易云音乐")) { t, a ->
                when (t) {
                    "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                    "app_launch" -> ok(JSONObject().put("launched", true), "com.netease.cloudmusic")
                    "wait_for" -> if (a.optString("condition") == "app_foreground") ok(JSONObject().put("met", true), "com.netease.cloudmusic")
                    else err(ErrorCode.E_TIMEOUT, "com.google.android.apps.authenticator2", "a11y", condExtra)
                    else -> error("安全终态后不得继续：$t")
                }
            }
        }

        // 6) Success reply (ok=true) whose foreground drifted to appfilter or blocked package must abort BEFORE ui_snapshot
        val (okDriftFilter, okDriftCalls) = runGeneric(JSONObject().put("app", "网易云音乐")) { t, _ ->
            when (t) {
                "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                "app_launch" -> ok(JSONObject().put("launched", true), "com.netease.cloudmusic")
                "wait_for" -> ok(JSONObject().put("met", true), "com.vivo.appfilter")
                else -> error("拦截漂移后不得继续：$t")
            }
        }
        assertEquals("handoff_required", okDriftFilter.getString("status"))
        assertEquals("SYSTEM_BLOCKER", okDriftFilter.getString("failure_code"))
        assertTrue(okDriftFilter.getBoolean("blocker_detected"))
        assertFalse(okDriftCalls.any { it.first == "ui_snapshot" })

        assertSafetyTerminal(ErrorCode.E_BLOCKED, "wait_app_foreground") {
            runGeneric(JSONObject().put("app", "网易云音乐")) { t, _ ->
                when (t) {
                    "foreground_app" -> ok(JSONObject().put("package", "com.android.launcher"), "com.android.launcher")
                    "app_launch" -> ok(JSONObject().put("launched", true), "com.netease.cloudmusic")
                    "wait_for" -> ok(JSONObject().put("met", true), "com.google.android.apps.authenticator2")
                    else -> error("安全终态后不得继续：$t")
                }
            }
        }
    }
}
