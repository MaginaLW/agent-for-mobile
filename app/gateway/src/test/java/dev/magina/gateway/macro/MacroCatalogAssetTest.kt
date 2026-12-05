package dev.magina.gateway.macro

import dev.magina.gateway.core.SafetyPolicy
import dev.magina.gateway.core.SkillPack
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

class MacroCatalogAssetTest {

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
        error("找不到 assets/skillpack 目录（user.dir=$userDir）")
    }

    private fun loadPack(): SkillPack {
        val dir = skillpackDir()
        return SkillPack(
            appsJson = JSONObject(File(dir, "apps.json").readText()),
            deeplinksJson = JSONObject(File(dir, "deeplinks.json").readText()),
            safetyJson = JSONObject(File(dir, "safety.json").readText()),
        )
    }

    private fun loadRealMacros(pack: SkillPack): MacroCatalog {
        val macroDir = File(skillpackDir(), "macros")
        val index = JSONObject(File(macroDir, "index.json").readText())
        val files = index.getJSONArray("files")
        assertTrue("macros/index.json 不得为空", files.length() >= 1)
        val raw = (0 until files.length()).map { idx ->
            JSONObject(File(macroDir, files.getString(idx)).readText())
        }
        return MacroCatalog(raw, pack::isBlockedApp)
    }

    @Test
    fun `real macro assets load cleanly and reflect verified vs unverified status`() {
        val pack = loadPack()
        val catalog = loadRealMacros(pack)

        val xhs = catalog.find("xhs_search_prepare")
        assertNotNull("必须加载 xhs_search_prepare", xhs)
        assertEquals("com.xingin.xhs", xhs!!.expectPackage)
        assertEquals("2026-11-25", xhs.verified)
        assertTrue(xhs.readonly)
        assertEquals(6, xhs.steps.size)

        val taobao = catalog.find("taobao_readonly_prepare")
        assertNotNull("必须加载 taobao_readonly_prepare", taobao)
        assertEquals("com.taobao.taobao", taobao!!.expectPackage)
        assertEquals("2026-11-25", taobao.verified)
        assertTrue(taobao.readonly)
        assertTrue(taobao.params.isEmpty())
        assertEquals(5, taobao.steps.size)

        val wechat = catalog.find("wechat_readonly_prepare")
        assertNotNull("必须加载 wechat_readonly_prepare", wechat)
        assertEquals("com.tencent.mm", wechat!!.expectPackage)
        assertEquals("2026-11-25", wechat.verified)
        assertTrue(wechat.readonly)
        assertTrue(wechat.params.isEmpty())
        assertEquals(5, wechat.steps.size)
        val wechatAllowedTools = setOf("foreground_app", "app_launch", "wait_for", "ui_snapshot")
        assertTrue(
            "wechat_readonly_prepare 严禁包含点击、输入或发送步骤",
            wechat.steps.all { it.tool in wechatAllowedTools },
        )

        val jd = catalog.find("jd_readonly_prepare")
        assertNotNull("必须加载 jd_readonly_prepare", jd)
        assertEquals("com.jingdong.app.mall", jd!!.expectPackage)
        assertEquals("", jd.verified)
        assertTrue(jd.readonly)
        assertTrue(jd.params.isEmpty())
        assertEquals(5, jd.steps.size)
        val jdReadonlyTools = setOf("foreground_app", "app_launch", "wait_for", "ui_snapshot")
        assertTrue(
            "jd_readonly_prepare 必须仅包含只读前置步骤",
            jd.steps.all { it.tool in jdReadonlyTools },
        )

        val bili = catalog.find("bili_readonly_prepare")
        assertNotNull("必须加载 bili_readonly_prepare", bili)
        assertEquals("tv.danmaku.bili", bili!!.expectPackage)
        assertEquals("2026-11-25", bili.verified)
        assertTrue(bili.readonly)
        assertTrue(bili.params.isEmpty())
        assertEquals(5, bili.steps.size)
        assertTrue(
            "bili_readonly_prepare 必须仅包含只读前置步骤",
            bili.steps.all { it.tool in jdReadonlyTools },
        )

        val safetyPolicy = SafetyPolicy(
            irreversibleWords = pack.dangerWords,
            retractableWords = pack.sendWords,
            sensitiveTargets = pack.sensitiveTargets,
            actionConfirmWords = pack.actionConfirmWords,
        )

        val biliFeed = catalog.find("bili_readonly_feed_prepare")
        assertNotNull("必须加载 bili_readonly_feed_prepare", biliFeed)
        assertEquals(2, biliFeed!!.version)
        assertEquals("tv.danmaku.bili", biliFeed.expectPackage)
        assertEquals("", biliFeed.verified)
        assertTrue(biliFeed.readonly)
        assertTrue(biliFeed.params.isEmpty())
        assertEquals(9, biliFeed.steps.size)
        assertEquals(
            listOf(
                "check_foreground",
                "launch_bili",
                "wait_bili_foreground",
                "wait_bili_settle",
                "observe_push_prompt",
                "find_dismiss_push_prompt",
                "dismiss_push_prompt",
                "wait_after_dismiss_settle",
                "read_bili_snapshot",
            ),
            biliFeed.steps.map { it.id },
        )
        assertFalse(biliFeed.steps.first { it.id == "wait_bili_foreground" }.optional)
        val biliSettle = biliFeed.steps.first { it.id == "wait_bili_settle" }
        assertTrue(biliSettle.optional)
        assertEquals("idle", biliSettle.argsTemplate.optString("condition"))
        assertEquals(3500, biliSettle.argsTemplate.optInt("timeout_ms"))
        val biliObserve = biliFeed.steps.first { it.id == "observe_push_prompt" }
        assertTrue(biliObserve.optional)
        assertEquals("text_appears", biliObserve.argsTemplate.optString("condition"))
        assertEquals("暂不开启", biliObserve.argsTemplate.optString("text"))
        assertEquals(1500, biliObserve.argsTemplate.optInt("timeout_ms"))
        val biliAfterDismissSettle = biliFeed.steps.first { it.id == "wait_after_dismiss_settle" }
        assertTrue(biliAfterDismissSettle.optional)
        assertEquals("idle", biliAfterDismissSettle.argsTemplate.optString("condition"))
        assertEquals(3000, biliAfterDismissSettle.argsTemplate.optInt("timeout_ms"))
        assertTrue(
            "bili_readonly_feed_prepare 的 ui_action 必须配置 skip_if_ref_missing=true",
            biliFeed.steps.filter { it.tool == "ui_action" }.all { it.skipIfRefMissing },
        )
        val dismissPushStep = biliFeed.steps.first { it.id == "find_dismiss_push_prompt" }
        assertEquals("button", dismissPushStep.argsTemplate.optString("role"))
        assertEquals("暂不开启", dismissPushStep.argsTemplate.optString("text"))
        assertFalse(dismissPushStep.argsTemplate.optBoolean("scroll_search", true))
        assertFalse(
            "暂不开启不应命中危险/确认词",
            safetyPolicy.containsProtectedActionKeyword("暂不开启"),
        )

        val taobaoOrders = catalog.find("taobao_orders_prepare")
        assertNotNull("必须加载 taobao_orders_prepare", taobaoOrders)
        assertEquals("com.taobao.taobao", taobaoOrders!!.expectPackage)
        assertEquals("2026-11-26", taobaoOrders.verified)
        assertTrue(taobaoOrders.readonly)
        assertTrue(taobaoOrders.params.isEmpty())
        assertEquals(11, taobaoOrders.steps.size)
        assertTrue(
            "taobao_orders_prepare 的 ui_action 必须配置 skip_if_ref_missing=true",
            taobaoOrders.steps.filter { it.tool == "ui_action" }.all { it.skipIfRefMissing },
        )
        val findMyTaobao = taobaoOrders.steps.first { it.id == "find_my_taobao" }
        assertEquals("button", findMyTaobao.argsTemplate.optString("role"))
        assertEquals("我的淘宝", findMyTaobao.argsTemplate.optString("desc"))
        assertFalse(findMyTaobao.argsTemplate.optBoolean("scroll_search", true))
        val findAllOrders = taobaoOrders.steps.first { it.id == "find_all_orders" }
        assertEquals("button", findAllOrders.argsTemplate.optString("role"))
        assertEquals("我的订单", findAllOrders.argsTemplate.optString("desc"))
        assertFalse(findAllOrders.argsTemplate.optBoolean("scroll_search", true))
        for (targetLabel in listOf("我的淘宝", "我的订单", "我的订单全部", "全部订单")) {
            assertFalse(
                "$targetLabel 不应命中危险/确认词",
                safetyPolicy.containsProtectedActionKeyword(targetLabel),
            )
        }

        val settingsCheck = catalog.find("settings_state_readonly_check")
        assertNotNull("必须加载 settings_state_readonly_check", settingsCheck)
        assertEquals("com.android.settings", settingsCheck!!.expectPackage)
        assertEquals("2026-11-27", settingsCheck.verified)
        assertTrue(settingsCheck.readonly)
        assertTrue(settingsCheck.params.containsKey("key"))
        assertEquals(1, settingsCheck.steps.size)
        assertEquals("system_get_state", settingsCheck.steps[0].tool)
        assertTrue(settingsCheck.steps[0].captureAsFinalSnapshot)

        val builtinPrepareExpectations = listOf(
            "gallery_readonly_prepare" to "com.vivo.gallery",
            "clock_readonly_prepare" to "com.android.BBKClock",
            "calendar_readonly_prepare" to "com.bbk.calendar",
            "notes_readonly_prepare" to "com.android.notes",
            "filemanager_readonly_prepare" to "com.android.filemanager",
            "calculator_readonly_prepare" to "com.android.bbkcalculator",
        )
        for ((macroId, expectedPkg) in builtinPrepareExpectations) {
            val spec = catalog.find(macroId)
            assertNotNull("必须加载 $macroId", spec)
            assertEquals(expectedPkg, spec!!.expectPackage)
            assertEquals("2026-11-27", spec.verified)
            assertTrue("$macroId 必须为只读宏", spec.readonly)
            assertTrue("$macroId 应无参数", spec.params.isEmpty())
            assertEquals(5, spec.steps.size)
            assertTrue(
                "$macroId 必须仅包含只读前置步骤",
                spec.steps.all { it.tool in jdReadonlyTools },
            )
        }

        val notificationsDigest = catalog.find("notifications_readonly_digest")
        assertNotNull("必须加载 notifications_readonly_digest", notificationsDigest)
        assertEquals("设置", notificationsDigest!!.app)
        assertEquals("com.android.settings", notificationsDigest.expectPackage)
        assertEquals("2026-11-29", notificationsDigest.verified)
        assertTrue(notificationsDigest.readonly)
        assertTrue(notificationsDigest.params.isEmpty())
        assertEquals(1, notificationsDigest.steps.size)
        assertEquals("notifications_list", notificationsDigest.steps[0].tool)
        assertEquals(20, notificationsDigest.steps[0].argsTemplate.getInt("limit"))
        assertTrue(notificationsDigest.steps[0].captureAsFinalSnapshot)

        val stage6b3bBuiltinExpectations = listOf(
            "weather_readonly_prepare" to "com.vivo.weather",
            "recorder_readonly_prepare" to "com.android.bbksoundrecorder",
            "browser_readonly_prepare" to "com.vivo.browser",
            "music_readonly_prepare" to "com.android.bbkmusic",
        )
        for ((macroId, expectedPkg) in stage6b3bBuiltinExpectations) {
            val spec = catalog.find(macroId)
            assertNotNull("必须加载 $macroId", spec)
            assertEquals(expectedPkg, spec!!.expectPackage)
            assertEquals("2026-11-29", spec.verified)
            assertTrue("$macroId 必须为只读宏", spec.readonly)
            assertTrue("$macroId 应无参数", spec.params.isEmpty())
            assertEquals(5, spec.steps.size)
            assertTrue(
                "$macroId 必须仅包含只读前置步骤",
                spec.steps.all { it.tool in jdReadonlyTools },
            )
        }

        val douyin = catalog.find("douyin_readonly_prepare")
        assertNotNull("必须加载 douyin_readonly_prepare", douyin)
        assertEquals("抖音", douyin!!.app)
        assertEquals("com.ss.android.ugc.aweme", douyin.expectPackage)
        assertEquals("2026-11-29", douyin.verified)
        assertTrue(douyin.readonly)
        assertTrue(douyin.params.isEmpty())
        assertEquals(6, douyin.steps.size)
        assertEquals(
            listOf(
                "check_foreground",
                "launch_douyin",
                "wait_douyin_foreground",
                "find_dismiss_notice",
                "dismiss_notice",
                "read_douyin_snapshot",
            ),
            douyin.steps.map { it.id },
        )
        assertTrue(
            "douyin_readonly_prepare 不得包含对自动播放短视频流必然超时的 wait_for(idle)",
            douyin.steps.none { it.tool == "wait_for" && it.argsTemplate.optString("condition") == "idle" },
        )
        assertTrue(
            "douyin_readonly_prepare 的 ui_action 必须配置 skip_if_ref_missing=true",
            douyin.steps.filter { it.tool == "ui_action" }.all { it.skipIfRefMissing },
        )
        val douyinDismissStep = douyin.steps.first { it.id == "find_dismiss_notice" }
        assertEquals("button", douyinDismissStep.argsTemplate.optString("role"))
        assertEquals("我知道了", douyinDismissStep.argsTemplate.optString("text"))
        assertFalse(douyinDismissStep.argsTemplate.optBoolean("scroll_search", true))
        assertTrue(douyinDismissStep.optional)
        assertEquals("dismiss_notice", douyinDismissStep.saveRef)
        assertFalse(
            "我知道了不应命中危险/确认词",
            safetyPolicy.containsProtectedActionKeyword("我知道了"),
        )

        for (absentSocialMacro in listOf("zhihu_readonly_prepare", "weibo_readonly_prepare", "kuaishou_readonly_prepare")) {
            assertEquals("未安装或已排除 App 不得注册宏：$absentSocialMacro", null, catalog.find(absentSocialMacro))
        }

        for (spec in catalog.all()) {
            assertFalse(pack.isBlockedApp(spec.expectPackage))
            val findStepBySlot = HashMap<String, MacroStepSpec>()
            for (step in spec.steps) {
                if (step.tool == "app_launch") {
                    assertTrue(
                        "${spec.id}/${step.id} app_launch 必须使用 name 参数",
                        step.argsTemplate.optString("name").isNotBlank() && !step.argsTemplate.has("app"),
                    )
                }
                if (step.tool == "ui_find" && step.saveRef != null) {
                    findStepBySlot[step.saveRef] = step
                }
                if (step.tool == "ui_action") {
                    assertTrue("${spec.id}/${step.id} ui_action 必须启用 skip_if_ref_missing", step.skipIfRefMissing)
                    val referencedSlots = MacroContract.extractReferencedRefSlots(step.argsTemplate)
                    assertTrue("${spec.id}/${step.id} ui_action 必须引用前序 save_ref 槽位", referencedSlots.isNotEmpty())
                    for (slot in referencedSlots) {
                        val sourceFind = findStepBySlot[slot]
                        assertNotNull("${spec.id}/${step.id} 引用的槽位 $slot 缺少 ui_find 来源", sourceFind)
                        assertTrue("${spec.id}/${sourceFind!!.id} 必须为 optional=true", sourceFind.optional)
                        assertEquals("${spec.id}/${sourceFind.id} 必须指定 role=button", "button", sourceFind.argsTemplate.optString("role"))
                        assertFalse(
                            "${spec.id}/${sourceFind.id} 必须显式配置 scroll_search=false",
                            sourceFind.argsTemplate.optBoolean("scroll_search", true),
                        )
                        val textLabel = sourceFind.argsTemplate.optString("text").trim()
                        val descLabel = sourceFind.argsTemplate.optString("desc").trim()
                        assertTrue(
                            "${spec.id}/${sourceFind.id} 必须提供非空 text 或 desc（严禁无标签点击）",
                            textLabel.isNotEmpty() || descLabel.isNotEmpty(),
                        )
                        if (textLabel.isNotEmpty()) {
                            assertFalse(
                                "${spec.id}/${sourceFind.id} 按钮 text「$textLabel」命中 safety.json 保护词表",
                                safetyPolicy.containsProtectedActionKeyword(textLabel),
                            )
                        }
                        if (descLabel.isNotEmpty()) {
                            assertFalse(
                                "${spec.id}/${sourceFind.id} 按钮 desc「$descLabel」命中 safety.json 保护词表",
                                safetyPolicy.containsProtectedActionKeyword(descLabel),
                            )
                        }
                    }
                }
            }
        }

        val listed = catalog.listForBrain()
        assertEquals(20, listed.getInt("count"))
        val byId = HashMap<String, JSONObject>()
        val macros = listed.getJSONArray("macros")
        for (i in 0 until macros.length()) {
            val item = macros.getJSONObject(i)
            assertFalse(pack.isBlockedApp(item.getString("expect_package")))
            byId[item.getString("id")] = item
        }
        assertEquals("verified", byId.getValue("xhs_search_prepare").getString("status"))
        assertEquals("2026-11-25", byId.getValue("xhs_search_prepare").getString("verified"))
        assertEquals("verified", byId.getValue("taobao_readonly_prepare").getString("status"))
        assertEquals("2026-11-25", byId.getValue("taobao_readonly_prepare").getString("verified"))
        assertEquals("verified", byId.getValue("wechat_readonly_prepare").getString("status"))
        assertEquals("2026-11-25", byId.getValue("wechat_readonly_prepare").getString("verified"))
        assertEquals("candidate_unverified", byId.getValue("jd_readonly_prepare").getString("status"))
        assertEquals("", byId.getValue("jd_readonly_prepare").getString("verified"))
        assertEquals("verified", byId.getValue("bili_readonly_prepare").getString("status"))
        assertEquals("2026-11-25", byId.getValue("bili_readonly_prepare").getString("verified"))
        assertEquals("candidate_unverified", byId.getValue("bili_readonly_feed_prepare").getString("status"))
        assertEquals("", byId.getValue("bili_readonly_feed_prepare").getString("verified"))
        assertEquals("verified", byId.getValue("taobao_orders_prepare").getString("status"))
        assertEquals("2026-11-26", byId.getValue("taobao_orders_prepare").getString("verified"))
        for (verifiedBuiltinId in listOf(
            "settings_state_readonly_check",
            "gallery_readonly_prepare",
            "clock_readonly_prepare",
            "calendar_readonly_prepare",
            "notes_readonly_prepare",
            "filemanager_readonly_prepare",
            "calculator_readonly_prepare",
        )) {
            assertEquals("verified", byId.getValue(verifiedBuiltinId).getString("status"))
            assertEquals("2026-11-27", byId.getValue(verifiedBuiltinId).getString("verified"))
        }
        for (verifiedNov29Id in listOf(
            "notifications_readonly_digest",
            "weather_readonly_prepare",
            "recorder_readonly_prepare",
            "browser_readonly_prepare",
            "music_readonly_prepare",
            "douyin_readonly_prepare",
        )) {
            assertEquals("verified", byId.getValue(verifiedNov29Id).getString("status"))
            assertEquals("2026-11-29", byId.getValue(verifiedNov29Id).getString("verified"))
            assertTrue(byId.getValue(verifiedNov29Id).getBoolean("readonly"))
        }
    }

    @Test
    fun `rejects blocked expect_package, nested macro tool, undeclared param, empty steps, duplicate id, and bad verified date`() {
        val pack = loadPack()
        val base = JSONObject(
            """
            {
              "id": "sample_macro",
              "version": 1,
              "app": "小红书",
              "expect_package": "com.xingin.xhs",
              "description": "test",
              "readonly": true,
              "verified": "",
              "params": {"keyword": {"type": "string", "required": true, "min_length": 1, "max_length": 32}},
              "steps": [{"id": "s1", "tool": "foreground_app", "args": {}}]
            }
            """.trimIndent(),
        )

        fun assertRejected(mutator: (JSONObject) -> Unit, expectedMsgPart: String) {
            val copy = JSONObject(base.toString())
            mutator(copy)
            try {
                MacroContract.parseMacroSpec(copy, pack::isBlockedApp)
                fail("预期应抛出 IllegalArgumentException（$expectedMsgPart）")
            } catch (e: IllegalArgumentException) {
                assertTrue("异常消息未包含 $expectedMsgPart：${e.message}", e.message?.contains(expectedMsgPart) == true)
            }
        }

        assertRejected({ it.put("expect_package", "com.eg.android.AlipayGphone") }, "黑名单")
        assertRejected({
            it.put(
                "steps",
                JSONArray().put(JSONObject().put("id", "s1").put("tool", "skill_macro_exec").put("args", JSONObject())),
            )
        }, "白名单")
        assertRejected({
            it.put(
                "steps",
                JSONArray().put(
                    JSONObject().put("id", "s1").put("tool", "open_uri")
                        .put("args", JSONObject().put("uri", "xhsdiscover://search?q={{missing}}")),
                ),
            )
        }, "未声明参数")
        assertRejected({ it.put("steps", JSONArray()) }, "steps")
        assertRejected({ it.put("verified", "2026/11/24") }, "verified")
        assertRejected({
            it.put(
                "steps",
                JSONArray().put(
                    JSONObject().put("id", "s1").put("tool", "ui_action")
                        .put("args", JSONObject().put("ref", "e1").put("action", "click"))
                        .put("skip_if_ref_missing", true),
                ),
            )
        }, "未引用")
        assertRejected({
            it.put(
                "steps",
                JSONArray().put(
                    JSONObject().put("id", "s1").put("tool", "ui_action")
                        .put("args", JSONObject().put("ref", "{{ref:missing}}").put("action", "click"))
                        .put("skip_if_ref_missing", true),
                ),
            )
        }, "未由前序步骤 save_ref 声明")

        try {
            MacroCatalog(listOf(base, JSONObject(base.toString())), pack::isBlockedApp)
            fail("重复宏 id 必须被拒绝")
        } catch (e: IllegalArgumentException) {
            assertTrue(e.message?.contains("重复宏定义") == true)
        }
    }

    @Test
    fun `rejects illegal optional steps and accepts allowlisted optional wait_for and ui_find`() {
        val pack = loadPack()
        val base = JSONObject(
            """
            {
              "id": "optional_contract_macro",
              "version": 1,
              "app": "哔哩哔哩",
              "expect_package": "tv.danmaku.bili",
              "description": "test optional whitelist",
              "readonly": true,
              "verified": "",
              "params": {},
              "steps": []
            }
            """.trimIndent(),
        )

        val validSteps = JSONArray()
            .put(JSONObject().put("id", "w1").put("tool", "wait_for").put("args", JSONObject().put("condition", "idle").put("timeout_ms", 1000)).put("optional", true))
            .put(JSONObject().put("id", "w2").put("tool", "wait_for").put("args", JSONObject().put("condition", "text_appears").put("text", "暂不开启").put("timeout_ms", 1000)).put("optional", true))
            .put(JSONObject().put("id", "f1").put("tool", "ui_find").put("args", JSONObject().put("text", "暂不开启")).put("optional", true))
        val validSpec = MacroContract.parseMacroSpec(
            JSONObject(base.toString()).put("steps", validSteps),
            pack::isBlockedApp,
        )
        assertEquals(3, validSpec.steps.size)
        assertTrue(validSpec.steps.all { it.optional })

        val rejectedCases = listOf(
            JSONObject().put("id", "bad_launch").put("tool", "app_launch").put("args", JSONObject().put("name", "哔哩哔哩")).put("optional", true),
            JSONObject().put("id", "bad_uri").put("tool", "open_uri").put("args", JSONObject().put("uri", "bilibili://home")).put("optional", true),
            JSONObject().put("id", "bad_action").put("tool", "ui_action").put("args", JSONObject().put("ref", "e1").put("action", "click")).put("optional", true),
            JSONObject().put("id", "bad_fg").put("tool", "wait_for").put("args", JSONObject().put("condition", "app_foreground").put("package", "tv.danmaku.bili")).put("optional", true),
            JSONObject().put("id", "bad_gone").put("tool", "wait_for").put("args", JSONObject().put("condition", "text_gone").put("text", "广告")).put("optional", true),
            JSONObject().put("id", "bad_final").put("tool", "ui_find").put("args", JSONObject().put("text", "暂不开启")).put("optional", true).put("capture_as_final_snapshot", true),
        )
        for (badStep in rejectedCases) {
            val copy = JSONObject(base.toString()).put("steps", JSONArray().put(badStep))
            try {
                MacroContract.parseMacroSpec(copy, pack::isBlockedApp)
                fail("非法 optional 步骤应被静态拒绝：${badStep.getString("id")}")
            } catch (_: IllegalArgumentException) {
                // expected
            }
        }
    }
}
