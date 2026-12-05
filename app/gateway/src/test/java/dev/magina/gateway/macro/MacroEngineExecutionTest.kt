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

    private fun skillpackDir(): File {
        val userDir = requireNotNull(System.getProperty("user.dir")) { "JVM 未提供 user.dir" }
        var cursor: File? = File(userDir).absoluteFile
        while (cursor != null) {
            listOf(
                File(cursor, "gateway/src/main/assets/skillpack"),
                File(cursor, "app/gateway/src/main/assets/skillpack"),
            ).firstOrNull(File::isDirectory)?.let { return it }
            cursor = cursor.parentFile
        }
        error("找不到 skillpack 目录")
    }

    private fun loadXhsCatalog(): MacroCatalog {
        val macroJson = JSONObject(File(skillpackDir(), "macros/xhs_search_prepare.json").readText())
        return MacroCatalog(listOf(macroJson)) { pkg ->
            pkg != null && pkg.startsWith("com.eg.android.AlipayGphone")
        }
    }

    private fun loadRealCatalog(): MacroCatalog {
        val macroDir = File(skillpackDir(), "macros")
        val files = JSONObject(File(macroDir, "index.json").readText()).getJSONArray("files")
        val raw = (0 until files.length()).map { idx ->
            JSONObject(File(macroDir, files.getString(idx)).readText())
        }
        return MacroCatalog(raw) { pkg ->
            pkg != null && pkg.startsWith("com.eg.android.AlipayGphone")
        }
    }

    private fun ctx(app: String, known: Boolean = true): JSONObject =
        JSONObject().put("app", app).put("activity", "").put("foreground_known", known)

    @Test
    fun `xhs_search_prepare completes end-to-end with urlencoded Chinese keyword and returns final snapshot`() {
        val catalog = loadXhsCatalog()
        val calls = mutableListOf<Pair<String, JSONObject>>()
        val engine = MacroEngine(
            catalog = catalog,
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("登录", "请先登录") },
        ) { tool, args ->
            calls.add(tool to args)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "a-1")
                "open_uri" -> Envelope.ok(JSONObject().put("opened", true).put("foreground_verified", true), ctx("com.xingin.xhs"), "a-2")
                "wait_for" -> Envelope.ok(JSONObject().put("satisfied", true), ctx("com.xingin.xhs"), "a-3")
                "ui_find" -> Envelope.err(GatewayError(ErrorCode.E_NOT_FOUND, "未见全部标签"), ctx("com.xingin.xhs"), "a-4")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("count", 2)
                        .put("elements", JSONArray().put(JSONObject().put("ref", "e1").put("text", "东京三日游攻略").put("desc", ""))),
                    ctx("com.xingin.xhs"),
                    "a-5",
                )
                else -> error("unexpected tool: $tool")
            }
        }

        val result = engine.run(
            JSONObject().put("name", "xhs_search_prepare").put("params", JSONObject().put("keyword", "东京三日游")),
        )

        assertEquals("completed", result.getString("status"))
        assertEquals(6, result.getInt("steps_executed"))
        assertEquals(listOf("check_all_tab"), (0 until result.getJSONArray("skipped_steps").length()).map {
            result.getJSONArray("skipped_steps").getString(it)
        })
        assertEquals(
            "xhsdiscover://search/result?keyword=%E4%B8%9C%E4%BA%AC%E4%B8%89%E6%97%A5%E6%B8%B8",
            calls[1].second.getString("uri"),
        )
        assertTrue(result.has("final_snapshot"))
        assertEquals(2, result.getJSONObject("final_snapshot").getInt("count"))
    }

    @Test
    fun `hands off cleanly without calling open_uri when already in xiaohongshu`() {
        val calls = mutableListOf<String>()
        val engine = MacroEngine(
            catalog = loadXhsCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { tool, _ ->
            calls.add(tool)
            Envelope.ok(JSONObject().put("package", "com.xingin.xhs"), ctx("com.xingin.xhs"), "a-1")
        }

        val res = engine.run(
            JSONObject().put("name", "xhs_search_prepare").put("params", JSONObject().put("keyword", "东京三日游")),
        )
        assertEquals("handoff_required", res.getString("status"))
        assertTrue(res.getBoolean("handoff_allowed"))
        assertEquals("check_foreground", res.getString("failed_step"))
        assertEquals("HANDOFF_PRECONDITION", res.getString("failure_code"))
        assertFalse(res.getBoolean("blocker_detected"))
        assertEquals(listOf("foreground_app"), calls)
    }

    @Test
    fun `detects vivo appfilter blocker and login wall as handoff_required`() {
        val blockerEngine = MacroEngine(
            catalog = loadXhsCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { tool, _ ->
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "a-1")
                "open_uri" -> Envelope.err(
                    GatewayError(
                        ErrorCode.E_VERIFY_FAIL,
                        "未切到 com.xingin.xhs",
                        extra = JSONObject().put("actual_package", "com.vivo.appfilter"),
                    ),
                    ctx("com.vivo.appfilter"),
                    "a-2",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val blockerRes = blockerEngine.run(
            JSONObject().put("name", "xhs_search_prepare").put("params", JSONObject().put("keyword", "东京")),
        )
        assertEquals("handoff_required", blockerRes.getString("status"))
        assertTrue(blockerRes.getBoolean("blocker_detected"))
        assertEquals("open_search_deeplink", blockerRes.getString("failed_step"))

        val loginWallEngine = MacroEngine(
            catalog = loadXhsCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("请先登录", "手机号登录") },
        ) { tool, _ ->
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "a-1")
                "open_uri", "wait_for", "ui_find" -> Envelope.ok(JSONObject(), ctx("com.xingin.xhs"), "a-2")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("elements", JSONArray().put(JSONObject().put("text", "请先登录后查看").put("desc", ""))),
                    ctx("com.xingin.xhs"),
                    "a-3",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val loginRes = loginWallEngine.run(
            JSONObject().put("name", "xhs_search_prepare").put("params", JSONObject().put("keyword", "东京")),
        )
        assertEquals("handoff_required", loginRes.getString("status"))
        assertEquals("LOGIN_WALL", loginRes.getString("failure_code"))
        assertTrue(loginRes.getBoolean("blocker_detected"))
    }

    @Test
    fun `safety terminal errors abort immediately with matching ErrorCode and handoff_allowed false`() {
        for (terminalCode in listOf(
            ErrorCode.E_BLOCKED,
            ErrorCode.E_CONFIRM_TIMEOUT,
            ErrorCode.E_STALE_REF,
            ErrorCode.E_CONFIRM_REQUIRED,
        )) {
            val calls = mutableListOf<String>()
            val engine = MacroEngine(
                catalog = loadXhsCatalog(),
                isBlockedApp = { false },
                loginWallKeywordsForPackage = { emptyList() },
            ) { tool, _ ->
                calls.add(tool)
                when (tool) {
                    "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "a-1")
                    "open_uri" -> Envelope.err(GatewayError(terminalCode, "safety fail"), ctx("com.android.launcher"), "a-2")
                    else -> error("后续步骤绝不允许在安全终态后执行: $tool")
                }
            }
            try {
                engine.run(
                    JSONObject().put("name", "xhs_search_prepare").put("params", JSONObject().put("keyword", "东京")),
                )
                fail("预期安全终态 $terminalCode 必须抛 GatewayError")
            } catch (e: GatewayError) {
                assertEquals(terminalCode, e.code)
                assertFalse(e.retryable)
                assertEquals(false, e.extra?.getBoolean("handoff_allowed"))
                assertEquals("open_search_deeplink", e.extra?.getString("failed_step"))
                assertEquals(listOf("foreground_app", "open_uri"), calls)
            }
        }
    }

    @Test
    fun `clears saved ref across mutating step and rejects invalid params`() {
        val rawMacro = JSONObject(
            """
            {
              "id": "click_then_reuse_ref",
              "version": 1,
              "app": "小红书",
              "expect_package": "com.xingin.xhs",
              "description": "verify savedRef cleared after mutation",
              "readonly": true,
              "verified": "",
              "params": {"q": {"type": "string", "required": true, "min_length": 1, "max_length": 10}},
              "steps": [
                {"id": "find1", "tool": "ui_find", "args": {"text": "{{q}}"}, "save_ref": "target"},
                {"id": "click1", "tool": "ui_action", "args": {"ref": "{{ref:target}}", "action": "click"}},
                {"id": "click2_stale", "tool": "ui_action", "args": {"ref": "{{ref:target}}", "action": "click"}}
              ]
            }
            """.trimIndent(),
        )
        val engine = MacroEngine(
            catalog = MacroCatalog(listOf(rawMacro)) { false },
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { tool, _ ->
            when (tool) {
                "ui_find" -> Envelope.ok(
                    JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-9"))),
                    ctx("com.xingin.xhs"),
                    "a-1",
                )
                "ui_action" -> Envelope.ok(JSONObject().put("done", true), ctx("com.xingin.xhs"), "a-2")
                else -> error("unexpected $tool")
            }
        }

        try {
            engine.run(JSONObject().put("name", "click_then_reuse_ref").put("params", JSONObject().put("q", "搜索")))
            fail("跨写动作复用旧 ref 必须抛 E_STALE_REF")
        } catch (e: GatewayError) {
            assertEquals(ErrorCode.E_STALE_REF, e.code)
        }

        for (badArgs in listOf(
            JSONObject().put("name", "click_then_reuse_ref"),
            JSONObject().put("name", "click_then_reuse_ref").put("params", JSONObject().put("q", "12345678901")),
            JSONObject().put("name", "click_then_reuse_ref").put("params", JSONObject().put("q", "ok").put("extra", "bad")),
        )) {
            try {
                engine.run(badArgs)
                fail("非法参数应抛 E_INVALID_ARG: $badArgs")
            } catch (e: GatewayError) {
                assertEquals(ErrorCode.E_INVALID_ARG, e.code)
            }
        }
    }

    @Test
    fun `taobao_readonly_prepare dispatches ToolCatalog-aligned args and captures final snapshot`() {
        val calls = mutableListOf<Pair<String, JSONObject>>()
        val engine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("登录", "请先登录") },
        ) { tool, args ->
            calls.add(tool to args)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "t-1")
                "app_launch" -> Envelope.ok(JSONObject().put("launched", true).put("foreground_verified", true), ctx("com.taobao.taobao"), "t-2")
                "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("com.taobao.taobao"), "t-3")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("count", 1)
                        .put("elements", JSONArray().put(JSONObject().put("ref", "e1").put("text", "我的淘宝").put("desc", ""))),
                    ctx("com.taobao.taobao"),
                    "t-4",
                )
                else -> error("unexpected tool: $tool")
            }
        }

        val res = engine.run(JSONObject().put("name", "taobao_readonly_prepare").put("params", JSONObject()))
        assertEquals("completed", res.getString("status"))
        assertEquals(5, res.getInt("steps_executed"))
        assertTrue(res.has("final_snapshot"))
        assertEquals(listOf("foreground_app", "app_launch", "wait_for", "wait_for", "ui_snapshot"), calls.map { it.first })

        assertEquals(0, calls[0].second.length())
        assertEquals("淘宝", calls[1].second.getString("name"))
        assertFalse(calls[1].second.has("app"))
        assertEquals("app_foreground", calls[2].second.getString("condition"))
        assertEquals("com.taobao.taobao", calls[2].second.getString("package"))
        assertEquals(5000, calls[2].second.getInt("timeout_ms"))
        assertEquals("idle", calls[3].second.getString("condition"))
        assertEquals(800, calls[3].second.getInt("quiet_ms"))
        assertEquals(5000, calls[3].second.getInt("timeout_ms"))
        assertEquals("full", calls[4].second.getString("scope"))
    }

    @Test
    fun `taobao_readonly_prepare hands off on appfilter blocker and login wall`() {
        val blockerCalls = mutableListOf<String>()
        val blockerEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("请先登录") },
        ) { tool, _ ->
            blockerCalls.add(tool)
            Envelope.ok(JSONObject().put("package", "com.vivo.appfilter"), ctx("com.vivo.appfilter"), "tb-1")
        }
        val blockerRes = blockerEngine.run(JSONObject().put("name", "taobao_readonly_prepare").put("params", JSONObject()))
        assertEquals("handoff_required", blockerRes.getString("status"))
        assertEquals("SYSTEM_BLOCKER", blockerRes.getString("failure_code"))
        assertTrue(blockerRes.getBoolean("blocker_detected"))
        assertEquals(listOf("foreground_app"), blockerCalls)

        val loginEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("请先登录", "手机号登录") },
        ) { tool, _ ->
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "tl-1")
                "app_launch", "wait_for" -> Envelope.ok(JSONObject(), ctx("com.taobao.taobao"), "tl-2")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("elements", JSONArray().put(JSONObject().put("text", "请先登录后查看订单").put("desc", ""))),
                    ctx("com.taobao.taobao"),
                    "tl-3",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val loginRes = loginEngine.run(JSONObject().put("name", "taobao_readonly_prepare").put("params", JSONObject()))
        assertEquals("handoff_required", loginRes.getString("status"))
        assertEquals("LOGIN_WALL", loginRes.getString("failure_code"))
        assertTrue(loginRes.getBoolean("blocker_detected"))
    }

    @Test
    fun `wechat_readonly_prepare dispatches ToolCatalog-aligned readonly steps without input or click`() {
        val calls = mutableListOf<Pair<String, JSONObject>>()
        val engine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { tool, args ->
            calls.add(tool to args)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "w-1")
                "app_launch" -> Envelope.ok(JSONObject().put("launched", true).put("foreground_verified", true), ctx("com.tencent.mm"), "w-2")
                "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("com.tencent.mm"), "w-3")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("count", 1)
                        .put("elements", JSONArray().put(JSONObject().put("ref", "e1").put("text", "微信").put("desc", ""))),
                    ctx("com.tencent.mm"),
                    "w-4",
                )
                else -> error("unexpected tool: $tool")
            }
        }

        val res = engine.run(JSONObject().put("name", "wechat_readonly_prepare").put("params", JSONObject()))
        assertEquals("completed", res.getString("status"))
        assertEquals(5, res.getInt("steps_executed"))
        assertTrue(res.has("final_snapshot"))
        assertEquals(listOf("foreground_app", "app_launch", "wait_for", "wait_for", "ui_snapshot"), calls.map { it.first })

        assertEquals(0, calls[0].second.length())
        assertEquals("微信", calls[1].second.getString("name"))
        assertFalse(calls[1].second.has("app"))
        assertEquals("app_foreground", calls[2].second.getString("condition"))
        assertEquals("com.tencent.mm", calls[2].second.getString("package"))
        assertEquals(5000, calls[2].second.getInt("timeout_ms"))
        assertEquals("idle", calls[3].second.getString("condition"))
        assertEquals(800, calls[3].second.getInt("quiet_ms"))
        assertEquals(5000, calls[3].second.getInt("timeout_ms"))
        assertEquals("full", calls[4].second.getString("scope"))
    }

    @Test
    fun `jd_readonly_prepare completes 5 readonly steps with app_launch name 京东 and returns final snapshot`() {
        val calls = mutableListOf<Pair<String, JSONObject>>()
        val engine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("登录", "请先登录") },
        ) { tool, args ->
            calls.add(tool to args)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "j-1")
                "app_launch" -> Envelope.ok(JSONObject().put("launched", true).put("foreground_verified", true), ctx("com.jingdong.app.mall"), "j-2")
                "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("com.jingdong.app.mall"), "j-3")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("count", 1)
                        .put("elements", JSONArray().put(JSONObject().put("ref", "e1").put("text", "我的京东").put("desc", ""))),
                    ctx("com.jingdong.app.mall"),
                    "j-4",
                )
                else -> error("unexpected tool: $tool")
            }
        }

        val res = engine.run(JSONObject().put("name", "jd_readonly_prepare").put("params", JSONObject()))
        assertEquals("completed", res.getString("status"))
        assertEquals(5, res.getInt("steps_executed"))
        assertTrue(res.has("final_snapshot"))
        assertEquals(1, res.getJSONObject("final_snapshot").getInt("count"))
        assertEquals(listOf("foreground_app", "app_launch", "wait_for", "wait_for", "ui_snapshot"), calls.map { it.first })

        assertEquals(0, calls[0].second.length())
        assertEquals("京东", calls[1].second.getString("name"))
        assertFalse(calls[1].second.has("app"))
        assertEquals("app_foreground", calls[2].second.getString("condition"))
        assertEquals("com.jingdong.app.mall", calls[2].second.getString("package"))
        assertEquals(5000, calls[2].second.getInt("timeout_ms"))
        assertEquals("idle", calls[3].second.getString("condition"))
        assertEquals(800, calls[3].second.getInt("quiet_ms"))
        assertEquals(5000, calls[3].second.getInt("timeout_ms"))
        assertEquals("full", calls[4].second.getString("scope"))
    }

    @Test
    fun `jd_readonly_prepare hands off on SYSTEM_BLOCKER and LOGIN_WALL`() {
        val blockerCalls = mutableListOf<String>()
        val blockerEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("请先登录") },
        ) { tool, _ ->
            blockerCalls.add(tool)
            Envelope.ok(JSONObject().put("package", "com.vivo.appfilter"), ctx("com.vivo.appfilter"), "jb-1")
        }
        val blockerRes = blockerEngine.run(JSONObject().put("name", "jd_readonly_prepare").put("params", JSONObject()))
        assertEquals("handoff_required", blockerRes.getString("status"))
        assertEquals("SYSTEM_BLOCKER", blockerRes.getString("failure_code"))
        assertTrue(blockerRes.getBoolean("blocker_detected"))
        assertEquals(listOf("foreground_app"), blockerCalls)

        val loginEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("请先登录", "手机号登录") },
        ) { tool, _ ->
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "jl-1")
                "app_launch", "wait_for" -> Envelope.ok(JSONObject(), ctx("com.jingdong.app.mall"), "jl-2")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("elements", JSONArray().put(JSONObject().put("text", "请先登录后查看订单").put("desc", ""))),
                    ctx("com.jingdong.app.mall"),
                    "jl-3",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val loginRes = loginEngine.run(JSONObject().put("name", "jd_readonly_prepare").put("params", JSONObject()))
        assertEquals("handoff_required", loginRes.getString("status"))
        assertEquals("LOGIN_WALL", loginRes.getString("failure_code"))
        assertTrue(loginRes.getBoolean("blocker_detected"))
    }

    @Test
    fun `bili_readonly_prepare completes 5 readonly steps with app_launch name 哔哩哔哩 and returns final snapshot`() {
        val calls = mutableListOf<Pair<String, JSONObject>>()
        val engine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("手机号登录", "扫码登录", "一键登录", "请先登录", "登录后即可") },
        ) { tool, args ->
            calls.add(tool to args)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "b-1")
                "app_launch" -> Envelope.ok(JSONObject().put("launched", true).put("foreground_verified", true), ctx("tv.danmaku.bili"), "b-2")
                "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "b-3")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("count", 2)
                        .put(
                            "elements",
                            JSONArray()
                                .put(JSONObject().put("ref", "e0").put("text", "登录").put("desc", ""))
                                .put(JSONObject().put("ref", "e1").put("text", "公开视频推荐").put("desc", "")),
                        ),
                    ctx("tv.danmaku.bili"),
                    "b-4",
                )
                else -> error("unexpected tool: $tool")
            }
        }

        val res = engine.run(JSONObject().put("name", "bili_readonly_prepare").put("params", JSONObject()))
        assertEquals("completed", res.getString("status"))
        assertEquals(5, res.getInt("steps_executed"))
        assertTrue(res.has("final_snapshot"))
        assertEquals(2, res.getJSONObject("final_snapshot").getInt("count"))
        assertEquals(listOf("foreground_app", "app_launch", "wait_for", "wait_for", "ui_snapshot"), calls.map { it.first })

        assertEquals(0, calls[0].second.length())
        assertEquals("哔哩哔哩", calls[1].second.getString("name"))
        assertFalse(calls[1].second.has("app"))
        assertEquals("app_foreground", calls[2].second.getString("condition"))
        assertEquals("tv.danmaku.bili", calls[2].second.getString("package"))
        assertEquals(5000, calls[2].second.getInt("timeout_ms"))
        assertEquals("idle", calls[3].second.getString("condition"))
        assertEquals(800, calls[3].second.getInt("quiet_ms"))
        assertEquals(5000, calls[3].second.getInt("timeout_ms"))
        assertEquals("full", calls[4].second.getString("scope"))
    }

    @Test
    fun `bili_readonly_prepare hands off on SYSTEM_BLOCKER and LOGIN_WALL`() {
        val blockerCalls = mutableListOf<String>()
        val blockerEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("请先登录") },
        ) { tool, _ ->
            blockerCalls.add(tool)
            Envelope.ok(JSONObject().put("package", "com.vivo.appfilter"), ctx("com.vivo.appfilter"), "bb-1")
        }
        val blockerRes = blockerEngine.run(JSONObject().put("name", "bili_readonly_prepare").put("params", JSONObject()))
        assertEquals("handoff_required", blockerRes.getString("status"))
        assertEquals("SYSTEM_BLOCKER", blockerRes.getString("failure_code"))
        assertTrue(blockerRes.getBoolean("blocker_detected"))
        assertEquals(listOf("foreground_app"), blockerCalls)

        val loginEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("手机号登录", "扫码登录", "一键登录", "请先登录", "登录后即可") },
        ) { tool, _ ->
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "bl-1")
                "app_launch", "wait_for" -> Envelope.ok(JSONObject(), ctx("tv.danmaku.bili"), "bl-2")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("elements", JSONArray().put(JSONObject().put("text", "请先登录后继续观看").put("desc", ""))),
                    ctx("tv.danmaku.bili"),
                    "bl-3",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val loginRes = loginEngine.run(JSONObject().put("name", "bili_readonly_prepare").put("params", JSONObject()))
        assertEquals("handoff_required", loginRes.getString("status"))
        assertEquals("LOGIN_WALL", loginRes.getString("failure_code"))
        assertTrue(loginRes.getBoolean("blocker_detected"))
    }

    @Test
    fun `bili_readonly_feed_prepare clicks dismiss prompt when unique and skips cleanly when absent or ambiguous`() {
        val clickCalls = mutableListOf<Pair<String, JSONObject>>()
        val clickEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("手机号登录", "扫码登录", "一键登录", "请先登录", "登录后即可") },
        ) { tool, args ->
            clickCalls.add(tool to args)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "bf-1")
                "app_launch" -> Envelope.ok(JSONObject().put("launched", true).put("foreground_verified", true), ctx("tv.danmaku.bili"), "bf-2")
                "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "bf-3")
                "ui_find" -> Envelope.ok(
                    JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-dismiss").put("text", "暂不开启"))),
                    ctx("tv.danmaku.bili"),
                    "bf-4",
                )
                "ui_action" -> Envelope.ok(JSONObject().put("clicked", true), ctx("tv.danmaku.bili"), "bf-5")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("count", 1)
                        .put("elements", JSONArray().put(JSONObject().put("ref", "e1").put("text", "公开视频标题").put("desc", ""))),
                    ctx("tv.danmaku.bili"),
                    "bf-6",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val clickedRes = clickEngine.run(JSONObject().put("name", "bili_readonly_feed_prepare").put("params", JSONObject()))
        assertEquals("completed", clickedRes.getString("status"))
        assertEquals(8, clickedRes.getInt("steps_executed"))
        assertEquals(0, clickedRes.getJSONArray("skipped_steps").length())
        val biliFindArgs = clickCalls.first { it.first == "ui_find" }.second
        assertEquals("button", biliFindArgs.optString("role"))
        assertEquals("暂不开启", biliFindArgs.optString("text"))
        assertFalse(biliFindArgs.optBoolean("scroll_search", true))
        assertEquals("e-dismiss", clickCalls.first { it.first == "ui_action" }.second.getString("ref"))

        val absentCalls = mutableListOf<String>()
        val absentEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("手机号登录", "扫码登录", "一键登录", "请先登录", "登录后即可") },
        ) { tool, _ ->
            absentCalls.add(tool)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "ba-1")
                "app_launch" -> Envelope.ok(JSONObject().put("launched", true).put("foreground_verified", true), ctx("tv.danmaku.bili"), "ba-2")
                "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "ba-3")
                "ui_find" -> Envelope.err(GatewayError(ErrorCode.E_NOT_FOUND, "未见暂不开启"), ctx("tv.danmaku.bili"), "ba-4")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("count", 1)
                        .put("elements", JSONArray().put(JSONObject().put("ref", "e1").put("text", "公开视频标题").put("desc", ""))),
                    ctx("tv.danmaku.bili"),
                    "ba-5",
                )
                else -> error("未命中的可选弹窗不应触发工具：$tool")
            }
        }
        val absentRes = absentEngine.run(JSONObject().put("name", "bili_readonly_feed_prepare").put("params", JSONObject()))
        assertEquals("completed", absentRes.getString("status"))
        assertFalse("ui_action" in absentCalls)
        assertEquals(
            listOf("find_dismiss_push_prompt", "dismiss_push_prompt"),
            (0 until absentRes.getJSONArray("skipped_steps").length()).map {
                absentRes.getJSONArray("skipped_steps").getString(it)
            },
        )

        val multiCalls = mutableListOf<String>()
        val multiEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { tool, _ ->
            multiCalls.add(tool)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "bm-1")
                "app_launch", "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "bm-2")
                "ui_find" -> Envelope.ok(
                    JSONObject().put(
                        "matches",
                        JSONArray()
                            .put(JSONObject().put("ref", "e-1"))
                            .put(JSONObject().put("ref", "e-2")),
                    ),
                    ctx("tv.danmaku.bili"),
                    "bm-3",
                )
                "ui_snapshot" -> Envelope.ok(
                    JSONObject().put("blocking_overlay", false).put("count", 0).put("elements", JSONArray()),
                    ctx("tv.danmaku.bili"),
                    "bm-4",
                )
                else -> error("多条匹配未绑定 ref 时不应触发：$tool")
            }
        }
        val multiRes = multiEngine.run(JSONObject().put("name", "bili_readonly_feed_prepare").put("params", JSONObject()))
        assertEquals("completed", multiRes.getString("status"))
        assertFalse("ui_action" in multiCalls)
        assertEquals(
            listOf("dismiss_push_prompt"),
            (0 until multiRes.getJSONArray("skipped_steps").length()).map {
                multiRes.getJSONArray("skipped_steps").getString(it)
            },
        )
    }

    @Test
    fun `taobao_orders_prepare navigates through my taobao and all orders and enforces login wall`() {
        val calls = mutableListOf<Pair<String, JSONObject>>()
        val engine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("登录", "请先登录") },
        ) { tool, args ->
            calls.add(tool to args)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "to-1")
                "app_launch" -> Envelope.ok(JSONObject().put("launched", true).put("foreground_verified", true), ctx("com.taobao.taobao"), "to-2")
                "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("com.taobao.taobao"), "to-3")
                "ui_find" -> {
                    assertEquals("button", args.optString("role"))
                    assertFalse(args.optBoolean("scroll_search", true))
                    val slotRef = when (args.optString("desc")) {
                        "我的淘宝" -> "e-my"
                        "我的订单" -> "e-orders"
                        else -> error("unexpected ui_find args: $args")
                    }
                    Envelope.ok(
                        JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", slotRef))),
                        ctx("com.taobao.taobao"),
                        "to-4",
                    )
                }
                "ui_action" -> Envelope.ok(JSONObject().put("clicked", true), ctx("com.taobao.taobao"), "to-5")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("count", 1)
                        .put("elements", JSONArray().put(JSONObject().put("ref", "e1").put("text", "全部订单").put("desc", ""))),
                    ctx("com.taobao.taobao"),
                    "to-6",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val res = engine.run(JSONObject().put("name", "taobao_orders_prepare").put("params", JSONObject()))
        assertEquals("completed", res.getString("status"))
        assertEquals(11, res.getInt("steps_executed"))
        assertEquals(0, res.getJSONArray("skipped_steps").length())
        val uiFindCalls = calls.filter { it.first == "ui_find" }.map { it.second }
        assertEquals(2, uiFindCalls.size)
        assertEquals("button", uiFindCalls[0].optString("role"))
        assertEquals("我的淘宝", uiFindCalls[0].optString("desc"))
        assertEquals("button", uiFindCalls[1].optString("role"))
        assertEquals("我的订单", uiFindCalls[1].optString("desc"))
        assertEquals(listOf("e-my", "e-orders"), calls.filter { it.first == "ui_action" }.map { it.second.getString("ref") })

        val loginWallEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("登录", "请先登录") },
        ) { tool, _ ->
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "tl-1")
                "app_launch", "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("com.taobao.taobao"), "tl-2")
                "ui_find" -> Envelope.err(GatewayError(ErrorCode.E_NOT_FOUND, "not found"), ctx("com.taobao.taobao"), "tl-3")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("elements", JSONArray().put(JSONObject().put("text", "请先登录淘宝").put("desc", ""))),
                    ctx("com.taobao.taobao"),
                    "tl-4",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val loginRes = loginWallEngine.run(JSONObject().put("name", "taobao_orders_prepare").put("params", JSONObject()))
        assertEquals("handoff_required", loginRes.getString("status"))
        assertEquals("LOGIN_WALL", loginRes.getString("failure_code"))
        assertTrue(loginRes.getBoolean("blocker_detected"))
        assertEquals(
            listOf("find_my_taobao", "open_my_taobao", "find_all_orders", "open_all_orders"),
            (0 until loginRes.getJSONArray("skipped_steps").length()).map {
                loginRes.getJSONArray("skipped_steps").getString(it)
            },
        )
    }

    @Test
    fun `skip_if_ref_missing never swallows safety terminal errors during real execution`() {
        val terminalCodes = listOf(
            ErrorCode.E_STALE_REF,
            ErrorCode.E_BLOCKED,
            ErrorCode.E_CONFIRM_REQUIRED,
            ErrorCode.E_CONFIRM_TIMEOUT,
            ErrorCode.E_PERM_MISSING,
        )
        assertEquals(
            MacroContract.SAFETY_TERMINAL_ERROR_CODES,
            terminalCodes.map { it.name }.toSet(),
        )
        for (terminalCode in terminalCodes) {
            val calls = mutableListOf<String>()
            val engine = MacroEngine(
                catalog = loadRealCatalog(),
                isBlockedApp = { false },
                loginWallKeywordsForPackage = { emptyList() },
            ) { tool, _ ->
                calls.add(tool)
                when (tool) {
                    "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "s-1")
                    "app_launch", "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "s-2")
                    "ui_find" -> Envelope.ok(
                        JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-dismiss"))),
                        ctx("tv.danmaku.bili"),
                        "s-3",
                    )
                    "ui_action" -> Envelope.err(
                        GatewayError(terminalCode, "safety failure on click"),
                        ctx("tv.danmaku.bili"),
                        "s-4",
                    )
                    else -> error("安全终态后不得继续执行：$tool")
                }
            }
            try {
                engine.run(JSONObject().put("name", "bili_readonly_feed_prepare").put("params", JSONObject()))
                fail("skip_if_ref_missing=true 绝不能吞掉执行期 $terminalCode")
            } catch (e: GatewayError) {
                assertEquals(terminalCode, e.code)
                assertFalse(e.retryable)
                assertEquals(false, e.extra?.getBoolean("handoff_allowed"))
                assertEquals("dismiss_push_prompt", e.extra?.getString("failed_step"))
                assertEquals(
                    listOf("foreground_app", "app_launch", "wait_for", "wait_for", "ui_find", "ui_action"),
                    calls,
                )
            }
        }
    }

    @Test
    fun `taobao_orders_prepare clears saved ref after clicking my taobao and skips second click cleanly when orders button missing`() {
        assertTrue("ui_action" in MacroContract.MUTATING_STEP_TOOLS)

        fun runCase(ordersNotFound: Boolean): Pair<JSONObject, List<Pair<String, JSONObject>>> {
            val calls = mutableListOf<Pair<String, JSONObject>>()
            val engine = MacroEngine(
                catalog = loadRealCatalog(),
                isBlockedApp = { false },
                loginWallKeywordsForPackage = { listOf("登录", "请先登录") },
            ) { tool, args ->
                calls.add(tool to args)
                when (tool) {
                    "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "to-1")
                    "app_launch" -> Envelope.ok(JSONObject().put("launched", true).put("foreground_verified", true), ctx("com.taobao.taobao"), "to-2")
                    "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("com.taobao.taobao"), "to-3")
                    "ui_find" -> when (args.optString("desc")) {
                        "我的淘宝" -> Envelope.ok(
                            JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-my"))),
                            ctx("com.taobao.taobao"),
                            "to-4",
                        )
                        "我的订单" -> if (ordersNotFound) {
                            Envelope.err(GatewayError(ErrorCode.E_NOT_FOUND, "未见我的订单"), ctx("com.taobao.taobao"), "to-5")
                        } else {
                            Envelope.ok(
                                JSONObject().put(
                                    "matches",
                                    JSONArray()
                                        .put(JSONObject().put("ref", "e-orders-1"))
                                        .put(JSONObject().put("ref", "e-orders-2")),
                                ),
                                ctx("com.taobao.taobao"),
                                "to-5",
                            )
                        }
                        else -> error("unexpected ui_find args: $args")
                    }
                    "ui_action" -> Envelope.ok(JSONObject().put("clicked", true), ctx("com.taobao.taobao"), "to-6")
                    "ui_snapshot" -> Envelope.ok(
                        JSONObject()
                            .put("blocking_overlay", false)
                            .put("count", 1)
                            .put("elements", JSONArray().put(JSONObject().put("ref", "e1").put("text", "我的淘宝页").put("desc", ""))),
                        ctx("com.taobao.taobao"),
                        "to-7",
                    )
                    else -> error("unexpected tool: $tool")
                }
            }
            val res = engine.run(JSONObject().put("name", "taobao_orders_prepare").put("params", JSONObject()))
            return res to calls
        }

        val (notFoundRes, notFoundCalls) = runCase(ordersNotFound = true)
        assertEquals("completed", notFoundRes.getString("status"))
        assertEquals(10, notFoundRes.getInt("steps_executed"))
        assertEquals(
            listOf("find_all_orders", "open_all_orders"),
            (0 until notFoundRes.getJSONArray("skipped_steps").length()).map {
                notFoundRes.getJSONArray("skipped_steps").getString(it)
            },
        )
        val notFoundCompleted = (0 until notFoundRes.getJSONArray("completed_steps").length()).map {
            notFoundRes.getJSONArray("completed_steps").getString(it)
        }
        assertTrue("wait_orders_settle" in notFoundCompleted)
        assertTrue("read_orders_snapshot" in notFoundCompleted)
        assertTrue(notFoundRes.has("final_snapshot"))
        assertEquals(listOf("e-my"), notFoundCalls.filter { it.first == "ui_action" }.map { it.second.getString("ref") })

        val (multiRes, multiCalls) = runCase(ordersNotFound = false)
        assertEquals("completed", multiRes.getString("status"))
        assertEquals(10, multiRes.getInt("steps_executed"))
        assertEquals(
            listOf("open_all_orders"),
            (0 until multiRes.getJSONArray("skipped_steps").length()).map {
                multiRes.getJSONArray("skipped_steps").getString(it)
            },
        )
        val multiCompleted = (0 until multiRes.getJSONArray("completed_steps").length()).map {
            multiRes.getJSONArray("completed_steps").getString(it)
        }
        assertTrue("wait_orders_settle" in multiCompleted)
        assertTrue("read_orders_snapshot" in multiCompleted)
        assertTrue(multiRes.has("final_snapshot"))
        assertEquals(listOf("e-my"), multiCalls.filter { it.first == "ui_action" }.map { it.second.getString("ref") })
    }

    @Test
    fun `settings_state_readonly_check queries system_get_state via L1 API without launching UI`() {
        val calls = mutableListOf<Pair<String, JSONObject>>()
        val engine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { tool, args ->
            calls.add(tool to args)
            when (tool) {
                "system_get_state" -> {
                    val key = args.getString("key")
                    if (key == "bluetooth") {
                        Envelope.ok(
                            JSONObject()
                                .put("value", "on")
                                .put("source", "BluetoothAdapter.isEnabled")
                                .put("cross_checked", false),
                            ctx("com.android.launcher"),
                            "st-1",
                        )
                    } else {
                        Envelope.err(
                            GatewayError(ErrorCode.E_UNSUPPORTED_KEY, "key「$key」不在白名单"),
                            ctx("com.android.launcher"),
                            "st-2",
                        )
                    }
                }
                else -> error("settings_state_readonly_check 不得调用 UI 工具：$tool")
            }
        }

        val okRes = engine.run(
            JSONObject()
                .put("name", "settings_state_readonly_check")
                .put("params", JSONObject().put("key", "bluetooth")),
        )
        assertEquals("completed", okRes.getString("status"))
        assertEquals(1, okRes.getInt("steps_executed"))
        assertEquals(listOf("system_get_state"), calls.map { it.first })
        assertEquals("bluetooth", calls[0].second.getString("key"))
        assertEquals("on", okRes.getJSONObject("final_snapshot").getString("value"))
        assertEquals("BluetoothAdapter.isEnabled", okRes.getJSONObject("final_snapshot").getString("source"))

        val badKeyRes = engine.run(
            JSONObject()
                .put("name", "settings_state_readonly_check")
                .put("params", JSONObject().put("key", "unknown_key")),
        )
        assertEquals("handoff_required", badKeyRes.getString("status"))
        assertEquals("E_UNSUPPORTED_KEY", badKeyRes.getString("failure_code"))
        assertTrue(badKeyRes.getBoolean("handoff_allowed"))
    }

    @Test
    fun `builtin system app readonly prepare macros launch target package cleanly and hand off on blocker`() {
        val targets = listOf(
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
            val calls = mutableListOf<Pair<String, JSONObject>>()
            val okEngine = MacroEngine(
                catalog = loadRealCatalog(),
                isBlockedApp = { false },
                loginWallKeywordsForPackage = { emptyList() },
            ) { tool, args ->
                calls.add(tool to args)
                when (tool) {
                    "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "bi-1")
                    "app_launch" -> Envelope.ok(JSONObject().put("launched", true).put("foreground_verified", true), ctx(pkg), "bi-2")
                    "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx(pkg), "bi-3")
                    "ui_snapshot" -> Envelope.ok(
                        JSONObject()
                            .put("blocking_overlay", false)
                            .put("count", 1)
                            .put("elements", JSONArray().put(JSONObject().put("ref", "e1").put("text", alias).put("desc", ""))),
                        ctx(pkg),
                        "bi-4",
                    )
                    else -> error("unexpected tool: $tool")
                }
            }
            val res = okEngine.run(JSONObject().put("name", macroId).put("params", JSONObject()))
            assertEquals("$macroId 应完成", "completed", res.getString("status"))
            assertEquals(5, res.getInt("steps_executed"))
            assertTrue(res.has("final_snapshot"))
            assertEquals(listOf("foreground_app", "app_launch", "wait_for", "wait_for", "ui_snapshot"), calls.map { it.first })
            assertEquals(alias, calls[1].second.getString("name"))
            assertEquals(pkg, calls[2].second.getString("package"))
        }

        val blockerEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { _, _ ->
            Envelope.ok(JSONObject().put("package", "com.vivo.appfilter"), ctx("com.vivo.appfilter"), "bi-b1")
        }
        val blockerRes = blockerEngine.run(JSONObject().put("name", "gallery_readonly_prepare").put("params", JSONObject()))
        assertEquals("handoff_required", blockerRes.getString("status"))
        assertEquals("SYSTEM_BLOCKER", blockerRes.getString("failure_code"))
        assertTrue(blockerRes.getBoolean("blocker_detected"))
    }

    @Test
    fun `notifications_readonly_digest queries notifications_list as readonly step and returns final_snapshot`() {
        assertTrue("notifications_list 应在 ALLOWED_STEP_TOOLS 白名单中", "notifications_list" in MacroContract.ALLOWED_STEP_TOOLS)
        assertFalse("notifications_list 属纯 R 级，不得加入 MUTATING_STEP_TOOLS", "notifications_list" in MacroContract.MUTATING_STEP_TOOLS)

        val calls = mutableListOf<Pair<String, JSONObject>>()
        val engine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { tool, args ->
            calls.add(tool to args)
            when (tool) {
                "notifications_list" -> Envelope.ok(
                    JSONObject()
                        .put(
                            "notifications",
                            JSONArray().put(
                                JSONObject()
                                    .put("id", "n-1234567890ab")
                                    .put("package", "com.vivo.weather")
                                    .put("title", "天气提醒")
                                    .put("text", "今日多云转晴"),
                            ),
                        )
                        .put("count", 1)
                        .put("matched_count", 1)
                        .put("total_active", 2)
                        .put("blocked_filtered_count", 0)
                        .put("self_excluded_count", 1)
                        .put("truncated", false)
                        .put("limit", args.getInt("limit"))
                        .put("channel_state", "connected"),
                    ctx("com.android.launcher"),
                    "nf-1",
                )
                else -> error("notifications_readonly_digest 不得调用其他工具：$tool")
            }
        }

        val res = engine.run(JSONObject().put("name", "notifications_readonly_digest").put("params", JSONObject()))
        assertEquals("completed", res.getString("status"))
        assertEquals(1, res.getInt("steps_executed"))
        assertEquals(listOf("notifications_list"), calls.map { it.first })
        assertEquals(20, calls[0].second.getInt("limit"))
        assertTrue(res.has("final_snapshot"))
        val snapshot = res.getJSONObject("final_snapshot")
        assertEquals(1, snapshot.getInt("count"))
        assertEquals("connected", snapshot.getString("channel_state"))
        assertEquals("天气提醒", snapshot.getJSONArray("notifications").getJSONObject(0).getString("title"))
    }

    @Test
    fun `notifications_readonly_digest aborts as safety terminal with handoff_allowed false on E_PERM_MISSING`() {
        val calls = mutableListOf<String>()
        val engine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { tool, _ ->
            calls.add(tool)
            Envelope.err(
                GatewayError(ErrorCode.E_PERM_MISSING, "未授予执行网关通知使用权", channel = "notif"),
                ctx("com.android.launcher"),
                "nf-perm-1",
            )
        }

        try {
            engine.run(JSONObject().put("name", "notifications_readonly_digest").put("params", JSONObject()))
            fail("E_PERM_MISSING 必须作为安全终态抛出 GatewayError")
        } catch (e: GatewayError) {
            assertEquals(ErrorCode.E_PERM_MISSING, e.code)
            assertFalse(e.retryable)
            assertEquals(false, e.extra?.getBoolean("handoff_allowed"))
            assertEquals("notifications_readonly_digest", e.extra?.getString("macro_id"))
            assertEquals("read_notifications_snapshot", e.extra?.getString("failed_step"))
            assertEquals(listOf("notifications_list"), calls)
        }
    }

    @Test
    fun `notifications_readonly_digest aborts as safety terminal with handoff_allowed false on E_BLOCKED`() {
        val calls = mutableListOf<String>()
        val engine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { tool, _ ->
            calls.add(tool)
            Envelope.err(
                GatewayError(ErrorCode.E_BLOCKED, "前台处于敏感黑名单应用，拒绝读取通知", channel = "safety"),
                ctx("com.eg.android.AlipayGphone"),
                "nf-blk-1",
            )
        }

        try {
            engine.run(JSONObject().put("name", "notifications_readonly_digest").put("params", JSONObject()))
            fail("E_BLOCKED 必须作为安全终态抛出 GatewayError")
        } catch (e: GatewayError) {
            assertEquals(ErrorCode.E_BLOCKED, e.code)
            assertFalse(e.retryable)
            assertEquals(false, e.extra?.getBoolean("handoff_allowed"))
            assertEquals("notifications_readonly_digest", e.extra?.getString("macro_id"))
            assertEquals("read_notifications_snapshot", e.extra?.getString("failed_step"))
            assertEquals(listOf("notifications_list"), calls)
        }
    }

    @Test
    fun `douyin_readonly_prepare handles optional notice dismiss, ignores bare login text, and hands off on login wall or blocker`() {
        val douyinLoginKeywords = listOf("手机号登录", "验证码登录", "一键登录", "请先登录", "登录后查看更多", "扫码登录")

        val clickCalls = mutableListOf<Pair<String, JSONObject>>()
        val clickEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { douyinLoginKeywords },
        ) { tool, args ->
            clickCalls.add(tool to args)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "dy-1")
                "app_launch" -> Envelope.ok(JSONObject().put("launched", true).put("foreground_verified", true), ctx("com.ss.android.ugc.aweme"), "dy-2")
                "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("com.ss.android.ugc.aweme"), "dy-3")
                "ui_find" -> Envelope.ok(
                    JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-notice").put("text", "我知道了"))),
                    ctx("com.ss.android.ugc.aweme"),
                    "dy-4",
                )
                "ui_action" -> Envelope.ok(JSONObject().put("clicked", true), ctx("com.ss.android.ugc.aweme"), "dy-5")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("count", 2)
                        .put(
                            "elements",
                            JSONArray()
                                .put(JSONObject().put("ref", "e0").put("text", "登录").put("desc", ""))
                                .put(JSONObject().put("ref", "e1").put("text", "公开推荐视频标题").put("desc", "")),
                        ),
                    ctx("com.ss.android.ugc.aweme"),
                    "dy-6",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val clickedRes = clickEngine.run(JSONObject().put("name", "douyin_readonly_prepare").put("params", JSONObject()))
        assertEquals("completed", clickedRes.getString("status"))
        assertEquals(6, clickedRes.getInt("steps_executed"))
        assertEquals(0, clickedRes.getJSONArray("skipped_steps").length())
        assertEquals(
            listOf("foreground_app", "app_launch", "wait_for", "ui_find", "ui_action", "ui_snapshot"),
            clickCalls.map { it.first },
        )
        val waitCalls = clickCalls.filter { it.first == "wait_for" }.map { it.second }
        assertEquals(1, waitCalls.size)
        assertEquals("app_foreground", waitCalls[0].optString("condition"))
        assertEquals("com.ss.android.ugc.aweme", waitCalls[0].optString("package"))
        assertEquals("抖音", clickCalls.first { it.first == "app_launch" }.second.getString("name"))
        val findArgs = clickCalls.first { it.first == "ui_find" }.second
        assertEquals("button", findArgs.optString("role"))
        assertEquals("我知道了", findArgs.optString("text"))
        assertFalse(findArgs.optBoolean("scroll_search", true))
        assertEquals("e-notice", clickCalls.first { it.first == "ui_action" }.second.getString("ref"))

        val absentCalls = mutableListOf<String>()
        val absentEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { douyinLoginKeywords },
        ) { tool, _ ->
            absentCalls.add(tool)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "dya-1")
                "app_launch", "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("com.ss.android.ugc.aweme"), "dya-2")
                "ui_find" -> Envelope.err(GatewayError(ErrorCode.E_NOT_FOUND, "未见我知道了"), ctx("com.ss.android.ugc.aweme"), "dya-3")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("count", 1)
                        .put("elements", JSONArray().put(JSONObject().put("ref", "e1").put("text", "推荐").put("desc", ""))),
                    ctx("com.ss.android.ugc.aweme"),
                    "dya-4",
                )
                else -> error("未命中的可选按钮不应触发：$tool")
            }
        }
        val absentRes = absentEngine.run(JSONObject().put("name", "douyin_readonly_prepare").put("params", JSONObject()))
        assertEquals("completed", absentRes.getString("status"))
        assertEquals(5, absentRes.getInt("steps_executed"))
        assertFalse("ui_action" in absentCalls)
        assertEquals(
            listOf("find_dismiss_notice", "dismiss_notice"),
            (0 until absentRes.getJSONArray("skipped_steps").length()).map {
                absentRes.getJSONArray("skipped_steps").getString(it)
            },
        )

        val loginWallEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { douyinLoginKeywords },
        ) { tool, _ ->
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "dyl-1")
                "app_launch", "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("com.ss.android.ugc.aweme"), "dyl-2")
                "ui_find" -> Envelope.err(GatewayError(ErrorCode.E_NOT_FOUND, "未见弹窗"), ctx("com.ss.android.ugc.aweme"), "dyl-3")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("elements", JSONArray().put(JSONObject().put("text", "手机号登录查看更多内容").put("desc", ""))),
                    ctx("com.ss.android.ugc.aweme"),
                    "dyl-4",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val loginRes = loginWallEngine.run(JSONObject().put("name", "douyin_readonly_prepare").put("params", JSONObject()))
        assertEquals("handoff_required", loginRes.getString("status"))
        assertEquals("LOGIN_WALL", loginRes.getString("failure_code"))
        assertTrue(loginRes.getBoolean("blocker_detected"))
    }

    @Test
    fun `canSkipOptionalFailure skips condition_timeout and rejects vision_error missing timeout_kind non-a11y and safety terminal`() {
        val idleStep = MacroStepSpec(
            id = "w_idle",
            tool = "wait_for",
            argsTemplate = JSONObject().put("condition", "idle").put("timeout_ms", 1000),
            optional = true,
        )
        val textAppearsStep = MacroStepSpec(
            id = "w_text",
            tool = "wait_for",
            argsTemplate = JSONObject().put("condition", "text_appears").put("text", "暂不开启"),
            optional = true,
        )
        val appFgStep = MacroStepSpec(
            id = "w_fg",
            tool = "wait_for",
            argsTemplate = JSONObject().put("condition", "app_foreground").put("package", "tv.danmaku.bili"),
            optional = true,
        )
        val findStep = MacroStepSpec(
            id = "f_btn",
            tool = "ui_find",
            argsTemplate = JSONObject().put("text", "暂不开启"),
            optional = true,
        )
        val conditionExtra = JSONObject().put("condition", "idle").put("timeout_kind", "condition_timeout")
        val visionExtra = JSONObject().put("condition", "text_appears").put("timeout_kind", "vision_error")

        assertTrue(canSkipOptionalFailure(idleStep, ErrorCode.E_TIMEOUT.name, "a11y", conditionExtra))
        assertTrue(canSkipOptionalFailure(textAppearsStep, ErrorCode.E_TIMEOUT.name, "a11y", conditionExtra))
        assertTrue(canSkipOptionalFailure(findStep, ErrorCode.E_NOT_FOUND.name, "a11y", null))

        assertFalse(canSkipOptionalFailure(idleStep.copy(optional = false), ErrorCode.E_TIMEOUT.name, "a11y", conditionExtra))
        assertFalse(canSkipOptionalFailure(textAppearsStep, ErrorCode.E_TIMEOUT.name, "a11y", visionExtra))
        assertFalse(canSkipOptionalFailure(idleStep, ErrorCode.E_TIMEOUT.name, "a11y", JSONObject().put("condition", "idle")))
        assertFalse(canSkipOptionalFailure(idleStep, ErrorCode.E_TIMEOUT.name, "a11y", null))
        assertFalse(canSkipOptionalFailure(idleStep, ErrorCode.E_TIMEOUT.name, "macro", conditionExtra))
        assertFalse(canSkipOptionalFailure(appFgStep, ErrorCode.E_TIMEOUT.name, "a11y", conditionExtra))
        assertFalse(canSkipOptionalFailure(findStep, ErrorCode.E_TIMEOUT.name, "a11y", conditionExtra))
        for (terminalCode in MacroContract.SAFETY_TERMINAL_ERROR_CODES) {
            assertFalse(canSkipOptionalFailure(idleStep, terminalCode, "a11y", conditionExtra))
            assertFalse(canSkipOptionalFailure(findStep, terminalCode, "a11y", null))
        }
    }

    @Test
    fun `optional wait_for skips condition_timeout, hands off on vision_error or missing timeout_kind or non-a11y, and aborts on safety terminal`() {
        fun buildEngine(
            waitForOutcome: (JSONObject) -> JSONObject,
        ): MacroEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { tool, args ->
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "ow-1")
                "app_launch" -> Envelope.ok(JSONObject().put("launched", true), ctx("tv.danmaku.bili"), "ow-2")
                "wait_for" -> waitForOutcome(args)
                "ui_find" -> Envelope.ok(
                    JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-dismiss"))),
                    ctx("tv.danmaku.bili"),
                    "ow-4",
                )
                "ui_action" -> Envelope.ok(JSONObject().put("clicked", true), ctx("tv.danmaku.bili"), "ow-5")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject().put("blocking_overlay", false).put("count", 1).put("elements", JSONArray()),
                    ctx("tv.danmaku.bili"),
                    "ow-6",
                )
                else -> error("unexpected tool: $tool")
            }
        }

        // 1) idle condition_timeout skipped cleanly while prompt dismissed and post-settle skipped
        val delayedRes = buildEngine { args ->
            when (args.optString("condition")) {
                "app_foreground" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "ow-fg")
                "idle" -> Envelope.err(
                    GatewayError(
                        ErrorCode.E_TIMEOUT,
                        "idle timeout",
                        channel = "a11y",
                        extra = JSONObject().put("condition", "idle").put("timeout_kind", "condition_timeout"),
                    ),
                    ctx("tv.danmaku.bili"),
                    "ow-idle",
                )
                else -> error("unexpected wait_for condition: $args")
            }
        }.run(JSONObject().put("name", "bili_readonly_feed_prepare").put("params", JSONObject()))

        assertEquals("completed", delayedRes.getString("status"))
        assertEquals(8, delayedRes.getInt("steps_executed"))
        assertEquals(
            listOf("wait_bili_settle", "wait_after_dismiss_settle"),
            (0 until delayedRes.getJSONArray("skipped_steps").length()).map {
                delayedRes.getJSONArray("skipped_steps").getString(it)
            },
        )
        val completedIds = (0 until delayedRes.getJSONArray("completed_steps").length()).map {
            delayedRes.getJSONArray("completed_steps").getString(it)
        }
        assertFalse("wait_bili_settle" in completedIds)
        assertFalse("wait_after_dismiss_settle" in completedIds)
        assertTrue("find_dismiss_push_prompt" in completedIds)
        assertTrue("dismiss_push_prompt" in completedIds)
        assertTrue("read_bili_snapshot" in completedIds)

        // 2) vision_error, missing timeout_kind, and non-a11y channel on optional wait_for(text_appears) must NOT be skipped
        val textAppearsCatalog = MacroCatalog(
            listOf(
                JSONObject()
                    .put("id", "inline_text_appears_optional")
                    .put("version", 1)
                    .put("app", "测试")
                    .put("expect_package", "tv.danmaku.bili")
                    .put("description", "inline optional text_appears contract")
                    .put("readonly", true)
                    .put("verified", "")
                    .put("params", JSONObject())
                    .put(
                        "steps",
                        JSONArray()
                            .put(
                                JSONObject()
                                    .put("id", "observe_push_prompt")
                                    .put("tool", "wait_for")
                                    .put(
                                        "args",
                                        JSONObject()
                                            .put("condition", "text_appears")
                                            .put("text", "暂不开启")
                                            .put("timeout_ms", 1500),
                                    )
                                    .put("optional", true),
                            )
                            .put(
                                JSONObject()
                                    .put("id", "read_snapshot")
                                    .put("tool", "ui_snapshot")
                                    .put("args", JSONObject().put("scope", "full"))
                                    .put("capture_as_final_snapshot", true),
                            ),
                    ),
            ),
            isBlockedApp = { false },
        )
        for (err in listOf(
            GatewayError(
                ErrorCode.E_TIMEOUT,
                "vision fail",
                channel = "a11y",
                extra = JSONObject().put("condition", "text_appears").put("timeout_kind", "vision_error"),
            ),
            GatewayError(
                ErrorCode.E_TIMEOUT,
                "missing timeout_kind",
                channel = "a11y",
                extra = JSONObject().put("condition", "text_appears"),
            ),
            GatewayError(
                ErrorCode.E_TIMEOUT,
                "wrong channel",
                channel = "vision",
                extra = JSONObject().put("condition", "text_appears").put("timeout_kind", "condition_timeout"),
            ),
        )) {
            val inlineEngine = MacroEngine(
                catalog = textAppearsCatalog,
                isBlockedApp = { false },
                loginWallKeywordsForPackage = { emptyList() },
            ) { tool, _ ->
                when (tool) {
                    "wait_for" -> Envelope.err(err, ctx("tv.danmaku.bili"), "ow-err")
                    else -> error("unexpected tool after non-skippable error: $tool")
                }
            }
            val handoffRes = inlineEngine.run(JSONObject().put("name", "inline_text_appears_optional").put("params", JSONObject()))

            assertEquals("handoff_required", handoffRes.getString("status"))
            assertEquals("observe_push_prompt", handoffRes.getString("failed_step"))
            assertEquals("E_TIMEOUT", handoffRes.getString("failure_code"))
        }

        // 3) safety terminal error on optional wait_for step must abort immediately
        try {
            buildEngine { args ->
                when (args.optString("condition")) {
                    "app_foreground" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "ow-ok")
                    "idle" -> Envelope.err(
                        GatewayError(ErrorCode.E_BLOCKED, "blocked during settle", channel = "safety"),
                        ctx("com.eg.android.AlipayGphone"),
                        "ow-blk",
                    )
                    else -> error("安全终态后不得继续执行")
                }
            }.run(JSONObject().put("name", "bili_readonly_feed_prepare").put("params", JSONObject()))
            fail("optional 步骤触发 E_BLOCKED 绝不能跳过")
        } catch (e: GatewayError) {
            assertEquals(ErrorCode.E_BLOCKED, e.code)
            assertFalse(e.retryable)
            assertEquals(false, e.extra?.getBoolean("handoff_allowed"))
            assertEquals("wait_bili_settle", e.extra?.getString("failed_step"))
        }
    }

    @Test
    fun `bili_readonly_feed_prepare intercepts blocking_overlay after dismissing prompt`() {
        val engine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { tool, _ ->
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "bo-1")
                "app_launch" -> Envelope.ok(JSONObject().put("launched", true), ctx("tv.danmaku.bili"), "bo-2")
                "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "bo-3")
                "ui_find" -> Envelope.ok(
                    JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-dismiss"))),
                    ctx("tv.danmaku.bili"),
                    "bo-4",
                )
                "ui_action" -> Envelope.ok(JSONObject().put("clicked", true), ctx("tv.danmaku.bili"), "bo-5")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", true)
                        .put("count", 1)
                        .put("elements", JSONArray().put(JSONObject().put("ref", "e1").put("text", "升级提示").put("desc", ""))),
                    ctx("tv.danmaku.bili"),
                    "bo-6",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val res = engine.run(JSONObject().put("name", "bili_readonly_feed_prepare").put("params", JSONObject()))
        assertEquals("handoff_required", res.getString("status"))
        assertEquals("BLOCKING_OVERLAY", res.getString("failure_code"))
        assertEquals("read_bili_snapshot", res.getString("failed_step"))
        assertTrue(res.getBoolean("blocker_detected"))
    }

    @Test
    fun `bili_search_prepare completes full UI search chain, skips absent push prompt, and hands off when required search controls miss`() {
        val biliLoginKeywords = listOf("手机号登录", "扫码登录", "一键登录", "请先登录", "登录后即可")

        // 1) Full happy path: dismiss push -> click search entry -> type keyword -> click search submit -> snapshot
        val happyCalls = mutableListOf<Pair<String, JSONObject>>()
        val happyEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { biliLoginKeywords },
        ) { tool, args ->
            happyCalls.add(tool to args)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "bs-1")
                "app_launch" -> Envelope.ok(JSONObject().put("launched", true).put("foreground_verified", true), ctx("tv.danmaku.bili"), "bs-2")
                "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "bs-3")
                "ui_find" -> {
                    val ref = when {
                        args.optString("text") == "暂不开启" && args.optString("role") == "button" -> "e-dismiss"
                        args.optString("text") == "Search Icon" && args.optString("role") == "button" -> "e-entry"
                        args.optString("role") == "input" -> "e-input"
                        args.optString("text") == "搜索" && args.optString("role") == "button" -> "e-submit"
                        else -> error("unexpected ui_find args: $args")
                    }
                    Envelope.ok(
                        JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", ref))),
                        ctx("tv.danmaku.bili"),
                        "bs-find",
                    )
                }
                "ui_action" -> Envelope.ok(JSONObject().put("clicked", true), ctx("tv.danmaku.bili"), "bs-click")
                "type_text" -> Envelope.ok(
                    JSONObject().put("committed", true).put("verified", true).put("readback", args.getString("text")),
                    ctx("tv.danmaku.bili"),
                    "bs-type",
                )
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("count", 2)
                        .put(
                            "elements",
                            JSONArray()
                                .put(JSONObject().put("ref", "e0").put("text", "登录").put("desc", ""))
                                .put(JSONObject().put("ref", "e1").put("text", "降噪耳机横评推荐").put("desc", "")),
                        ),
                    ctx("tv.danmaku.bili"),
                    "bs-snap",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val happyRes = happyEngine.run(
            JSONObject().put("name", "bili_search_prepare").put("params", JSONObject().put("keyword", "降噪耳机")),
        )
        assertEquals("completed", happyRes.getString("status"))
        assertEquals(16, happyRes.getInt("steps_executed"))
        assertEquals(0, happyRes.getJSONArray("skipped_steps").length())
        assertTrue(happyRes.has("final_snapshot"))
        assertEquals("哔哩哔哩", happyCalls.first { it.first == "app_launch" }.second.getString("name"))
        assertEquals(listOf("e-dismiss", "e-entry", "e-submit"), happyCalls.filter { it.first == "ui_action" }.map { it.second.getString("ref") })
        val typeArgs = happyCalls.single { it.first == "type_text" }.second
        assertEquals("e-input", typeArgs.getString("ref"))
        assertEquals("降噪耳机", typeArgs.getString("text"))
        assertEquals("replace", typeArgs.getString("mode"))

        // 2) Auxiliary push prompt absent + optional idle waits time out -> skipped cleanly while core 6 search steps still complete
        val auxSkipCalls = mutableListOf<Pair<String, JSONObject>>()
        val auxSkipEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { biliLoginKeywords },
        ) { tool, args ->
            auxSkipCalls.add(tool to args)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "bsk-1")
                "app_launch" -> Envelope.ok(JSONObject().put("launched", true), ctx("tv.danmaku.bili"), "bsk-2")
                "wait_for" -> if (args.optString("condition") == "app_foreground") {
                    Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "bsk-fg")
                } else {
                    Envelope.err(
                        GatewayError(
                            ErrorCode.E_TIMEOUT,
                            "idle timeout",
                            channel = "a11y",
                            extra = JSONObject().put("condition", "idle").put("timeout_kind", "condition_timeout"),
                        ),
                        ctx("tv.danmaku.bili"),
                        "bsk-idle",
                    )
                }
                "ui_find" -> when {
                    args.optString("text") == "暂不开启" -> Envelope.err(GatewayError(ErrorCode.E_NOT_FOUND, "未见暂不开启"), ctx("tv.danmaku.bili"), "bsk-nopush")
                    args.optString("text") == "Search Icon" && args.optString("role") == "button" -> Envelope.ok(
                        JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-entry"))),
                        ctx("tv.danmaku.bili"),
                        "bsk-entry",
                    )
                    args.optString("role") == "input" -> Envelope.ok(
                        JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-input"))),
                        ctx("tv.danmaku.bili"),
                        "bsk-input",
                    )
                    args.optString("text") == "搜索" && args.optString("role") == "button" -> Envelope.ok(
                        JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-submit"))),
                        ctx("tv.danmaku.bili"),
                        "bsk-submit",
                    )
                    else -> error("unexpected ui_find args: $args")
                }
                "ui_action" -> Envelope.ok(JSONObject().put("clicked", true), ctx("tv.danmaku.bili"), "bsk-click")
                "type_text" -> Envelope.ok(
                    JSONObject().put("committed", true).put("verified", true).put("readback", args.getString("text")),
                    ctx("tv.danmaku.bili"),
                    "bsk-type",
                )
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("count", 1)
                        .put("elements", JSONArray().put(JSONObject().put("ref", "e1").put("text", "东京三日游攻略视频").put("desc", ""))),
                    ctx("tv.danmaku.bili"),
                    "bsk-snap",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val auxSkipRes = auxSkipEngine.run(
            JSONObject().put("name", "bili_search_prepare").put("params", JSONObject().put("keyword", "东京三日游")),
        )
        assertEquals("completed", auxSkipRes.getString("status"))
        assertEquals(listOf("e-entry", "e-submit"), auxSkipCalls.filter { it.first == "ui_action" }.map { it.second.getString("ref") })
        assertEquals(1, auxSkipCalls.count { it.first == "type_text" })
        assertTrue(auxSkipRes.has("final_snapshot"))
        val auxSkippedIds = (0 until auxSkipRes.getJSONArray("skipped_steps").length()).map {
            auxSkipRes.getJSONArray("skipped_steps").getString(it)
        }
        assertEquals(
            listOf(
                "wait_bili_settle",
                "find_dismiss_push_prompt",
                "dismiss_push_prompt",
                "wait_after_dismiss_settle",
                "wait_search_page_settle",
                "wait_results_settle",
            ),
            auxSkippedIds,
        )

        // 3) Required find_search_entry misses -> handoff_required(handoff_allowed=true), never false-completes homepage
        val missEntryCalls = mutableListOf<String>()
        val missEntryEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { biliLoginKeywords },
        ) { tool, args ->
            missEntryCalls.add(tool)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "bme-1")
                "app_launch", "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "bme-2")
                "ui_find" -> Envelope.err(GatewayError(ErrorCode.E_NOT_FOUND, "not found: $args"), ctx("tv.danmaku.bili"), "bme-find")
                else -> error("搜索入口未命中时应立即 handoff，不得继续执行：$tool")
            }
        }
        val missEntryRes = missEntryEngine.run(
            JSONObject().put("name", "bili_search_prepare").put("params", JSONObject().put("keyword", "东京三日游")),
        )
        assertEquals("handoff_required", missEntryRes.getString("status"))
        assertTrue(missEntryRes.getBoolean("handoff_allowed"))
        assertFalse(missEntryRes.getBoolean("blocker_detected"))
        assertEquals("find_search_entry", missEntryRes.getString("failed_step"))
        assertEquals("E_NOT_FOUND", missEntryRes.getString("failure_code"))
        assertFalse("ui_action" in missEntryCalls)
        assertFalse("type_text" in missEntryCalls)
        assertFalse("ui_snapshot" in missEntryCalls)

        // 4) Required find_search_input misses -> handoff_required(handoff_allowed=true) at find_search_input
        val missInputCalls = mutableListOf<String>()
        val missInputEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { biliLoginKeywords },
        ) { tool, args ->
            missInputCalls.add(tool)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "bmi-1")
                "app_launch", "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "bmi-2")
                "ui_find" -> if (args.optString("text") == "Search Icon" && args.optString("role") == "button") {
                    Envelope.ok(JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-entry"))), ctx("tv.danmaku.bili"), "bmi-entry")
                } else {
                    Envelope.err(GatewayError(ErrorCode.E_NOT_FOUND, "not found: $args"), ctx("tv.danmaku.bili"), "bmi-miss")
                }
                "ui_action" -> Envelope.ok(JSONObject().put("clicked", true), ctx("tv.danmaku.bili"), "bmi-click")
                else -> error("搜索输入框未命中时应立即 handoff，不得继续执行：$tool")
            }
        }
        val missInputRes = missInputEngine.run(
            JSONObject().put("name", "bili_search_prepare").put("params", JSONObject().put("keyword", "东京三日游")),
        )
        assertEquals("handoff_required", missInputRes.getString("status"))
        assertTrue(missInputRes.getBoolean("handoff_allowed"))
        assertFalse(missInputRes.getBoolean("blocker_detected"))
        assertEquals("find_search_input", missInputRes.getString("failed_step"))
        assertEquals("E_NOT_FOUND", missInputRes.getString("failure_code"))
        assertFalse("type_text" in missInputCalls)
        assertFalse("ui_snapshot" in missInputCalls)

        // 5) Required find_search_submit misses -> handoff_required(handoff_allowed=true) at find_search_submit
        val missSubmitEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { biliLoginKeywords },
        ) { tool, args ->
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "bms-1")
                "app_launch", "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "bms-2")
                "ui_find" -> when {
                    args.optString("text") == "Search Icon" && args.optString("role") == "button" -> Envelope.ok(
                        JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-entry"))),
                        ctx("tv.danmaku.bili"),
                        "bms-entry",
                    )
                    args.optString("role") == "input" -> Envelope.ok(
                        JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-input"))),
                        ctx("tv.danmaku.bili"),
                        "bms-input",
                    )
                    else -> Envelope.err(GatewayError(ErrorCode.E_NOT_FOUND, "not found"), ctx("tv.danmaku.bili"), "bms-miss")
                }
                "ui_action" -> Envelope.ok(JSONObject().put("clicked", true), ctx("tv.danmaku.bili"), "bms-click")
                "type_text" -> Envelope.ok(JSONObject().put("committed", true).put("verified", true), ctx("tv.danmaku.bili"), "bms-type")
                else -> error("搜索提交按钮未命中时应立即 handoff，不得继续执行：$tool")
            }
        }
        val missSubmitRes = missSubmitEngine.run(
            JSONObject().put("name", "bili_search_prepare").put("params", JSONObject().put("keyword", "东京三日游")),
        )
        assertEquals("handoff_required", missSubmitRes.getString("status"))
        assertTrue(missSubmitRes.getBoolean("handoff_allowed"))
        assertFalse(missSubmitRes.getBoolean("blocker_detected"))
        assertEquals("find_search_submit", missSubmitRes.getString("failed_step"))
        assertEquals("E_NOT_FOUND", missSubmitRes.getString("failure_code"))

        // 6) Ambiguous search_input (2 matches -> save_ref not written) fails closed instead of false-completing
        val ambigCalls = mutableListOf<String>()
        val ambigEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { biliLoginKeywords },
        ) { tool, args ->
            ambigCalls.add(tool)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "bsa-1")
                "app_launch", "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "bsa-2")
                "ui_find" -> when {
                    args.optString("role") == "input" -> Envelope.ok(
                        JSONObject().put(
                            "matches",
                            JSONArray().put(JSONObject().put("ref", "e-in-1")).put(JSONObject().put("ref", "e-in-2")),
                        ),
                        ctx("tv.danmaku.bili"),
                        "bsa-in",
                    )
                    args.optString("text") == "Search Icon" -> Envelope.ok(
                        JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-entry"))),
                        ctx("tv.danmaku.bili"),
                        "bsa-entry",
                    )
                    else -> Envelope.err(GatewayError(ErrorCode.E_NOT_FOUND, "not found"), ctx("tv.danmaku.bili"), "bsa-miss")
                }
                "ui_action" -> Envelope.ok(JSONObject().put("clicked", true), ctx("tv.danmaku.bili"), "bsa-click")
                else -> error("多候选 input 未写入 ref 时不得继续执行：$tool")
            }
        }
        try {
            ambigEngine.run(
                JSONObject().put("name", "bili_search_prepare").put("params", JSONObject().put("keyword", "东京三日游")),
            )
            fail("多候选 search_input 缺失 ref 绝不能假完成，应抛 E_STALE_REF")
        } catch (e: GatewayError) {
            assertEquals(ErrorCode.E_STALE_REF, e.code)
            assertFalse("type_text" in ambigCalls)
            assertFalse("ui_snapshot" in ambigCalls)
        }
    }

    @Test
    fun `bili_search_prepare hands off on appfilter and login wall and aborts zero-handoff on E_BLOCKED`() {
        val biliLoginKeywords = listOf("手机号登录", "扫码登录", "一键登录", "请先登录", "登录后即可")

        // 1) com.vivo.appfilter blocker
        val blockerCalls = mutableListOf<String>()
        val blockerEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { biliLoginKeywords },
        ) { tool, _ ->
            blockerCalls.add(tool)
            Envelope.ok(JSONObject().put("package", "com.vivo.appfilter"), ctx("com.vivo.appfilter"), "bsb-1")
        }
        val blockerRes = blockerEngine.run(
            JSONObject().put("name", "bili_search_prepare").put("params", JSONObject().put("keyword", "东京三日游")),
        )
        assertEquals("handoff_required", blockerRes.getString("status"))
        assertEquals("SYSTEM_BLOCKER", blockerRes.getString("failure_code"))
        assertTrue(blockerRes.getBoolean("blocker_detected"))
        assertTrue(blockerRes.getBoolean("handoff_allowed"))
        assertEquals(listOf("foreground_app"), blockerCalls)

        // 2) LOGIN_WALL on snapshot after core search chain completes
        val loginEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { biliLoginKeywords },
        ) { tool, args ->
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "bsl-1")
                "app_launch", "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "bsl-2")
                "ui_find" -> when {
                    args.optString("text") == "暂不开启" -> Envelope.err(GatewayError(ErrorCode.E_NOT_FOUND, "miss"), ctx("tv.danmaku.bili"), "bsl-3p")
                    args.optString("text") == "Search Icon" -> Envelope.ok(JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-entry"))), ctx("tv.danmaku.bili"), "bsl-3e")
                    args.optString("role") == "input" -> Envelope.ok(JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-in"))), ctx("tv.danmaku.bili"), "bsl-3i")
                    args.optString("text") == "搜索" -> Envelope.ok(JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-sub"))), ctx("tv.danmaku.bili"), "bsl-3s")
                    else -> error("unexpected ui_find: $args")
                }
                "ui_action" -> Envelope.ok(JSONObject().put("clicked", true), ctx("tv.danmaku.bili"), "bsl-click")
                "type_text" -> Envelope.ok(JSONObject().put("committed", true).put("verified", true), ctx("tv.danmaku.bili"), "bsl-type")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("elements", JSONArray().put(JSONObject().put("text", "请先登录后查看更多").put("desc", ""))),
                    ctx("tv.danmaku.bili"),
                    "bsl-4",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val loginRes = loginEngine.run(
            JSONObject().put("name", "bili_search_prepare").put("params", JSONObject().put("keyword", "东京三日游")),
        )
        assertEquals("handoff_required", loginRes.getString("status"))
        assertEquals("LOGIN_WALL", loginRes.getString("failure_code"))
        assertTrue(loginRes.getBoolean("blocker_detected"))

        // 3) E_BLOCKED on type_text must abort zero-handoff
        val blockedCalls = mutableListOf<String>()
        val blockedEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { biliLoginKeywords },
        ) { tool, args ->
            blockedCalls.add(tool)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "bst-1")
                "app_launch", "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("tv.danmaku.bili"), "bst-2")
                "ui_find" -> when {
                    args.optString("text") == "暂不开启" -> Envelope.err(GatewayError(ErrorCode.E_NOT_FOUND, "miss"), ctx("tv.danmaku.bili"), "bst-3m")
                    args.optString("text") == "Search Icon" -> Envelope.ok(JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-entry"))), ctx("tv.danmaku.bili"), "bst-3e")
                    args.optString("role") == "input" -> Envelope.ok(JSONObject().put("matches", JSONArray().put(JSONObject().put("ref", "e-in"))), ctx("tv.danmaku.bili"), "bst-3i")
                    else -> error("安全终态后严禁继续执行 ui_find：$args")
                }
                "ui_action" -> Envelope.ok(JSONObject().put("clicked", true), ctx("tv.danmaku.bili"), "bst-click")
                "type_text" -> Envelope.err(
                    GatewayError(ErrorCode.E_BLOCKED, "输入目标处于敏感黑名单", channel = "safety"),
                    ctx("com.eg.android.AlipayGphone"),
                    "bst-4",
                )
                else -> error("安全终态后严禁继续执行：$tool")
            }
        }
        try {
            blockedEngine.run(
                JSONObject().put("name", "bili_search_prepare").put("params", JSONObject().put("keyword", "东京三日游")),
            )
            fail("bili_search_prepare 触发 E_BLOCKED 必须抛出 GatewayError")
        } catch (e: GatewayError) {
            assertEquals(ErrorCode.E_BLOCKED, e.code)
            assertFalse(e.retryable)
            assertEquals(false, e.extra?.getBoolean("handoff_allowed"))
            assertEquals("bili_search_prepare", e.extra?.getString("macro_id"))
            assertEquals("type_search_keyword", e.extra?.getString("failed_step"))
            assertEquals("type_text", blockedCalls.last())
        }

        // 4) Invalid keyword param rejected before any step executes
        for (badArgs in listOf(
            JSONObject().put("name", "bili_search_prepare").put("params", JSONObject()),
            JSONObject().put("name", "bili_search_prepare").put("params", JSONObject().put("keyword", "   ")),
            JSONObject().put("name", "bili_search_prepare").put("params", JSONObject().put("keyword", "a".repeat(65))),
        )) {
            try {
                blockerEngine.run(badArgs)
                fail("非法 keyword 参数应抛 E_INVALID_ARG: $badArgs")
            } catch (e: GatewayError) {
                assertEquals(ErrorCode.E_INVALID_ARG, e.code)
            }
        }
    }

    @Test
    fun `taobao_search_prepare completes with urlencoded Chinese keyword and skips optional idle timeout`() {
        val calls = mutableListOf<Pair<String, JSONObject>>()
        val engine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("登录", "请先登录") },
        ) { tool, args ->
            calls.add(tool to args)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "ts-1")
                "open_uri" -> Envelope.ok(JSONObject().put("opened", true).put("foreground_verified", true), ctx("com.taobao.taobao"), "ts-2")
                "wait_for" -> if (args.optString("condition") == "app_foreground") {
                    Envelope.ok(JSONObject().put("met", true), ctx("com.taobao.taobao"), "ts-3")
                } else {
                    Envelope.err(
                        GatewayError(
                            ErrorCode.E_TIMEOUT,
                            "idle timeout",
                            channel = "a11y",
                            extra = JSONObject().put("condition", "idle").put("timeout_kind", "condition_timeout"),
                        ),
                        ctx("com.taobao.taobao"),
                        "ts-4",
                    )
                }
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("count", 2)
                        .put("elements", JSONArray().put(JSONObject().put("ref", "e1").put("text", "无线鼠标 静音办公").put("desc", ""))),
                    ctx("com.taobao.taobao"),
                    "ts-5",
                )
                else -> error("unexpected tool: $tool")
            }
        }

        val res = engine.run(
            JSONObject().put("name", "taobao_search_prepare").put("params", JSONObject().put("keyword", "无线鼠标")),
        )
        assertEquals("completed", res.getString("status"))
        assertEquals(5, res.getInt("steps_executed"))
        assertEquals(
            listOf("wait_results_settle"),
            (0 until res.getJSONArray("skipped_steps").length()).map { res.getJSONArray("skipped_steps").getString(it) },
        )
        assertEquals(listOf("foreground_app", "open_uri", "wait_for", "wait_for", "ui_snapshot"), calls.map { it.first })
        assertEquals(
            "taobao://s.taobao.com?q=%E6%97%A0%E7%BA%BF%E9%BC%A0%E6%A0%87",
            calls[1].second.getString("uri"),
        )
        assertEquals("app_foreground", calls[2].second.getString("condition"))
        assertEquals("com.taobao.taobao", calls[2].second.getString("package"))
        assertEquals("idle", calls[3].second.getString("condition"))
        assertEquals(4000, calls[3].second.getInt("timeout_ms"))
        assertTrue(res.has("final_snapshot"))
        assertEquals(2, res.getJSONObject("final_snapshot").getInt("count"))
    }

    @Test
    fun `taobao_search_prepare hands off on foreground precondition, appfilter, E_VERIFY_FAIL, login wall, and aborts zero-handoff on E_BLOCKED`() {
        // 1) Already in Taobao -> HANDOFF_PRECONDITION without calling open_uri
        val fgCalls = mutableListOf<String>()
        val fgEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("登录", "请先登录") },
        ) { tool, _ ->
            fgCalls.add(tool)
            Envelope.ok(JSONObject().put("package", "com.taobao.taobao"), ctx("com.taobao.taobao"), "tsf-1")
        }
        val fgRes = fgEngine.run(
            JSONObject().put("name", "taobao_search_prepare").put("params", JSONObject().put("keyword", "无线鼠标")),
        )
        assertEquals("handoff_required", fgRes.getString("status"))
        assertTrue(fgRes.getBoolean("handoff_allowed"))
        assertEquals("check_foreground", fgRes.getString("failed_step"))
        assertEquals("HANDOFF_PRECONDITION", fgRes.getString("failure_code"))
        assertFalse(fgRes.getBoolean("blocker_detected"))
        assertEquals(listOf("foreground_app"), fgCalls)

        // 2) com.vivo.appfilter blocker
        val appfilterEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { _, _ ->
            Envelope.ok(JSONObject().put("package", "com.vivo.appfilter"), ctx("com.vivo.appfilter"), "tsa-1")
        }
        val appfilterRes = appfilterEngine.run(
            JSONObject().put("name", "taobao_search_prepare").put("params", JSONObject().put("keyword", "无线鼠标")),
        )
        assertEquals("handoff_required", appfilterRes.getString("status"))
        assertEquals("SYSTEM_BLOCKER", appfilterRes.getString("failure_code"))
        assertTrue(appfilterRes.getBoolean("blocker_detected"))

        // 3) Candidate deeplink E_VERIFY_FAIL -> handoff_required(handoff_allowed=true) for in-app search box fallback
        val verifyFailCalls = mutableListOf<String>()
        val verifyFailEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("请先登录") },
        ) { tool, _ ->
            verifyFailCalls.add(tool)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "tsv-1")
                "open_uri" -> Envelope.err(
                    GatewayError(
                        ErrorCode.E_VERIFY_FAIL,
                        "深链未落地 com.taobao.taobao",
                        channel = "intent",
                        fallback = "改用 app_launch(淘宝) 后从站内搜索框输入",
                        extra = JSONObject().put("actual_package", "com.android.launcher"),
                    ),
                    ctx("com.android.launcher"),
                    "tsv-2",
                )
                else -> error("E_VERIFY_FAIL 后不得继续执行：$tool")
            }
        }
        val verifyFailRes = verifyFailEngine.run(
            JSONObject().put("name", "taobao_search_prepare").put("params", JSONObject().put("keyword", "降噪耳机")),
        )
        assertEquals("handoff_required", verifyFailRes.getString("status"))
        assertTrue(verifyFailRes.getBoolean("handoff_allowed"))
        assertEquals("open_search_deeplink", verifyFailRes.getString("failed_step"))
        assertEquals("E_VERIFY_FAIL", verifyFailRes.getString("failure_code"))
        assertFalse(verifyFailRes.getBoolean("blocker_detected"))
        assertEquals(listOf("foreground_app", "open_uri"), verifyFailCalls)

        // 4) LOGIN_WALL on snapshot
        val loginEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { listOf("请先登录", "手机号登录") },
        ) { tool, _ ->
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "tsl-1")
                "open_uri", "wait_for" -> Envelope.ok(JSONObject().put("met", true), ctx("com.taobao.taobao"), "tsl-2")
                "ui_snapshot" -> Envelope.ok(
                    JSONObject()
                        .put("blocking_overlay", false)
                        .put("elements", JSONArray().put(JSONObject().put("text", "请先登录后查看商品").put("desc", ""))),
                    ctx("com.taobao.taobao"),
                    "tsl-3",
                )
                else -> error("unexpected tool: $tool")
            }
        }
        val loginRes = loginEngine.run(
            JSONObject().put("name", "taobao_search_prepare").put("params", JSONObject().put("keyword", "无线鼠标")),
        )
        assertEquals("handoff_required", loginRes.getString("status"))
        assertEquals("LOGIN_WALL", loginRes.getString("failure_code"))
        assertTrue(loginRes.getBoolean("blocker_detected"))

        // 5) E_BLOCKED safety terminal -> zero-handoff GatewayError
        val blockedCalls = mutableListOf<String>()
        val blockedEngine = MacroEngine(
            catalog = loadRealCatalog(),
            isBlockedApp = { false },
            loginWallKeywordsForPackage = { emptyList() },
        ) { tool, _ ->
            blockedCalls.add(tool)
            when (tool) {
                "foreground_app" -> Envelope.ok(JSONObject().put("package", "com.android.launcher"), ctx("com.android.launcher"), "tsblk-1")
                "open_uri" -> Envelope.err(
                    GatewayError(ErrorCode.E_BLOCKED, "命中敏感黑名单应用", channel = "safety"),
                    ctx("com.eg.android.AlipayGphone"),
                    "tsblk-2",
                )
                else -> error("安全终态后严禁继续执行：$tool")
            }
        }
        try {
            blockedEngine.run(
                JSONObject().put("name", "taobao_search_prepare").put("params", JSONObject().put("keyword", "无线鼠标")),
            )
            fail("taobao_search_prepare 触发 E_BLOCKED 必须抛出 GatewayError")
        } catch (e: GatewayError) {
            assertEquals(ErrorCode.E_BLOCKED, e.code)
            assertFalse(e.retryable)
            assertEquals(false, e.extra?.getBoolean("handoff_allowed"))
            assertEquals("taobao_search_prepare", e.extra?.getString("macro_id"))
            assertEquals("open_search_deeplink", e.extra?.getString("failed_step"))
            assertEquals(listOf("foreground_app", "open_uri"), blockedCalls)
        }
    }
}
