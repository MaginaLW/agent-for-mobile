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

    private data class MacroExpectation(
        val id: String,
        val pkg: String,
        val verified: String,
        val steps: Int,
        val params: Set<String> = emptySet(),
        val readonlyOnlyTools: Boolean = false,
        val app: String? = null,
    )

    private fun skillpackDir(): File {
        var cursor: File? = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        while (cursor != null) {
            listOf(File(cursor, "gateway/src/main/assets/skillpack"), File(cursor, "app/gateway/src/main/assets/skillpack"))
                .firstOrNull(File::isDirectory)?.let { return it }
            cursor = cursor.parentFile
        }
        error("找不到 assets/skillpack 目录")
    }

    private fun loadPack(): SkillPack {
        val dir = skillpackDir()
        return SkillPack(
            JSONObject(File(dir, "apps.json").readText()),
            JSONObject(File(dir, "deeplinks.json").readText()),
            JSONObject(File(dir, "safety.json").readText()),
        )
    }

    private fun loadRealMacros(pack: SkillPack): MacroCatalog {
        val macroDir = File(skillpackDir(), "macros")
        val files = JSONObject(File(macroDir, "index.json").readText()).getJSONArray("files")
        assertTrue("macros/index.json 不得为空", files.length() >= 1)
        return MacroCatalog((0 until files.length()).map { JSONObject(File(macroDir, files.getString(it)).readText()) }, pack::isBlockedApp)
    }

    @Test
    fun `real macro assets load cleanly, satisfy safety invariants, and list 22 macros`() {
        val pack = loadPack()
        val catalog = loadRealMacros(pack)
        val safetyPolicy = SafetyPolicy(
            irreversibleWords = pack.dangerWords,
            retractableWords = pack.sendWords,
            sensitiveTargets = pack.sensitiveTargets,
            actionConfirmWords = pack.actionConfirmWords,
        )
        val readonlyPrepareTools = setOf("foreground_app", "app_launch", "wait_for", "ui_snapshot")

        val expected = listOf(
            MacroExpectation("xhs_search_prepare", "com.xingin.xhs", "2026-11-25", 6, setOf("keyword")),
            MacroExpectation("taobao_readonly_prepare", "com.taobao.taobao", "2026-11-25", 5, readonlyOnlyTools = true),
            MacroExpectation("wechat_readonly_prepare", "com.tencent.mm", "2026-11-25", 5, readonlyOnlyTools = true),
            MacroExpectation("jd_readonly_prepare", "com.jingdong.app.mall", "", 5, readonlyOnlyTools = true),
            MacroExpectation("bili_readonly_prepare", "tv.danmaku.bili", "2026-11-25", 5, readonlyOnlyTools = true),
            MacroExpectation("bili_readonly_feed_prepare", "tv.danmaku.bili", "2026-12-05", 8),
            MacroExpectation("taobao_orders_prepare", "com.taobao.taobao", "2026-11-26", 11),
            MacroExpectation("settings_state_readonly_check", "com.android.settings", "2026-11-27", 1, setOf("key")),
            MacroExpectation("gallery_readonly_prepare", "com.vivo.gallery", "2026-11-27", 5, readonlyOnlyTools = true),
            MacroExpectation("clock_readonly_prepare", "com.android.BBKClock", "2026-11-27", 5, readonlyOnlyTools = true),
            MacroExpectation("calendar_readonly_prepare", "com.bbk.calendar", "2026-11-27", 5, readonlyOnlyTools = true),
            MacroExpectation("notes_readonly_prepare", "com.android.notes", "2026-11-27", 5, readonlyOnlyTools = true),
            MacroExpectation("filemanager_readonly_prepare", "com.android.filemanager", "2026-11-27", 5, readonlyOnlyTools = true),
            MacroExpectation("calculator_readonly_prepare", "com.android.bbkcalculator", "2026-11-27", 5, readonlyOnlyTools = true),
            MacroExpectation("notifications_readonly_digest", "com.android.settings", "2026-11-29", 1, app = "设置"),
            MacroExpectation("weather_readonly_prepare", "com.vivo.weather", "2026-11-29", 5, readonlyOnlyTools = true),
            MacroExpectation("recorder_readonly_prepare", "com.android.bbksoundrecorder", "2026-11-29", 5, readonlyOnlyTools = true),
            MacroExpectation("browser_readonly_prepare", "com.vivo.browser", "2026-11-29", 5, readonlyOnlyTools = true),
            MacroExpectation("music_readonly_prepare", "com.android.bbkmusic", "2026-11-29", 5, readonlyOnlyTools = true),
            MacroExpectation("douyin_readonly_prepare", "com.ss.android.ugc.aweme", "2026-11-29", 6, app = "抖音"),
            MacroExpectation("bili_search_prepare", "tv.danmaku.bili", "2026-12-06", 16, setOf("keyword"), app = "哔哩哔哩"),
            MacroExpectation("taobao_search_prepare", "com.taobao.taobao", "2026-12-05", 5, setOf("keyword"), app = "淘宝"),
        )
        assertEquals(22, expected.size)

        val listed = catalog.listForBrain()
        assertEquals(22, listed.getInt("count"))
        val byId = (0 until listed.getJSONArray("macros").length()).associate { i ->
            val item = listed.getJSONArray("macros").getJSONObject(i)
            assertFalse(pack.isBlockedApp(item.getString("expect_package")))
            item.getString("id") to item
        }

        for (exp in expected) {
            val spec = catalog.find(exp.id)
            assertNotNull("必须加载 ${exp.id}", spec)
            assertEquals(exp.pkg, spec!!.expectPackage)
            assertEquals(exp.verified, spec.verified)
            assertTrue(spec.readonly)
            assertEquals(exp.params, spec.params.keys)
            assertEquals(exp.steps, spec.steps.size)
            if (exp.app != null) assertEquals(exp.app, spec.app)
            if (exp.readonlyOnlyTools) assertTrue("${exp.id} 仅含只读前置步骤", spec.steps.all { it.tool in readonlyPrepareTools })
            val listedItem = byId.getValue(exp.id)
            assertEquals(if (exp.verified.isNotEmpty()) "verified" else "candidate_unverified", listedItem.getString("status"))
            assertEquals(exp.verified, listedItem.getString("verified"))
            assertTrue(listedItem.getBoolean("readonly"))
        }

        // 未安装/已排除 App 不得注册宏
        for (absent in listOf("zhihu_readonly_prepare", "weibo_readonly_prepare", "kuaishou_readonly_prepare")) {
            assertEquals(null, catalog.find(absent))
        }

        // 专项关键结构契约：bili_readonly_feed_prepare / taobao_orders_prepare / settings / notifications / douyin / bili_search / taobao_search
        val biliFeed = catalog.find("bili_readonly_feed_prepare")!!
        assertEquals(2, biliFeed.version)
        assertFalse(biliFeed.steps.first { it.id == "wait_bili_foreground" }.optional)
        assertTrue(biliFeed.steps.filter { it.tool == "wait_for" && it.argsTemplate.optString("condition") == "idle" }.all { it.optional })
        assertTrue(biliFeed.steps.filter { it.tool == "ui_action" }.all { it.skipIfRefMissing })

        val taobaoOrders = catalog.find("taobao_orders_prepare")!!
        assertTrue(taobaoOrders.steps.filter { it.tool == "ui_action" }.all { it.skipIfRefMissing })
        for (label in listOf("暂不开启", "我的淘宝", "我的订单", "我的订单全部", "全部订单", "我知道了", "搜索")) {
            assertFalse("$label 不应命中危险/确认词", safetyPolicy.containsProtectedActionKeyword(label))
        }

        val settingsCheck = catalog.find("settings_state_readonly_check")!!
        assertEquals("system_get_state", settingsCheck.steps[0].tool)
        assertTrue(settingsCheck.steps[0].captureAsFinalSnapshot)

        val notifDigest = catalog.find("notifications_readonly_digest")!!
        assertEquals("notifications_list", notifDigest.steps[0].tool)
        assertEquals(20, notifDigest.steps[0].argsTemplate.getInt("limit"))
        assertTrue(notifDigest.steps[0].captureAsFinalSnapshot)

        val douyin = catalog.find("douyin_readonly_prepare")!!
        assertTrue("douyin 不得包含 wait_for(idle)", douyin.steps.none { it.tool == "wait_for" && it.argsTemplate.optString("condition") == "idle" })
        assertTrue(douyin.steps.filter { it.tool == "ui_action" }.all { it.skipIfRefMissing })

        val biliSearch = catalog.find("bili_search_prepare")!!
        assertFalse(biliSearch.steps.first { it.id == "wait_bili_foreground" }.optional)
        assertTrue(biliSearch.steps.filter { it.tool == "wait_for" && it.argsTemplate.optString("condition") == "idle" }.all { it.optional })
        // 核心 6 步搜索必须必填（防首页假完成）
        for (reqId in listOf("find_search_entry", "open_search_entry", "find_search_input", "type_search_keyword", "find_search_submit", "submit_search")) {
            val s = biliSearch.steps.first { it.id == reqId }
            assertFalse("$reqId 必填", s.optional)
            assertFalse("$reqId 不得 skip_if_ref_missing", s.skipIfRefMissing)
        }
        val biliSnap = biliSearch.steps.first { it.id == "read_results_snapshot" }
        assertTrue(biliSnap.captureAsFinalSnapshot && biliSnap.assertions?.blockingOverlayFalse == true && biliSnap.assertions?.noLoginWall == true)

        val taobaoSearch = catalog.find("taobao_search_prepare")!!
        assertEquals("com.taobao.taobao", taobaoSearch.steps.first { it.id == "check_foreground" }.handoffIfForegroundIs)
        assertTrue("com.vivo.appfilter" in taobaoSearch.steps.first { it.id == "check_foreground" }.assertions?.notPackages.orEmpty())
        assertEquals("taobao://s.taobao.com?q={{keyword|urlencode}}", taobaoSearch.steps.first { it.id == "open_search_deeplink" }.argsTemplate.optString("uri"))
        assertTrue(taobaoSearch.steps.first { it.id == "wait_results_settle" }.optional)
        assertTrue(taobaoSearch.steps.first { it.id == "read_results_snapshot" }.let { it.captureAsFinalSnapshot && it.assertions?.noLoginWall == true })

        // 全局安全不变量：非黑名单 + app_launch 用 name + ui_action/type_text 必须引用前序 save_ref 且无保护词/无 scroll_search
        for (spec in catalog.all()) {
            assertFalse(pack.isBlockedApp(spec.expectPackage))
            val findBySlot = HashMap<String, MacroStepSpec>()
            for (step in spec.steps) {
                if (step.tool == "app_launch") {
                    assertTrue("${spec.id}/${step.id}", step.argsTemplate.optString("name").isNotBlank() && !step.argsTemplate.has("app"))
                }
                if (step.tool == "ui_find" && step.saveRef != null) findBySlot[step.saveRef] = step
                if (step.tool == "ui_action" || step.tool == "type_text") {
                    val slots = MacroContract.extractReferencedRefSlots(step.argsTemplate)
                    assertTrue("${spec.id}/${step.id} 必须引用 save_ref", slots.isNotEmpty())
                    val expectedRole = if (step.tool == "ui_action") "button" else "input"
                    for (slot in slots) {
                        val src = findBySlot[slot]
                        assertNotNull("${spec.id}/${step.id} 缺少 ui_find 来源 $slot", src)
                        assertEquals(src!!.optional, step.skipIfRefMissing)
                        assertEquals(expectedRole, src.argsTemplate.optString("role"))
                        assertFalse(src.argsTemplate.optBoolean("scroll_search", true))
                        if (step.tool == "ui_action") {
                            val t = src.argsTemplate.optString("text").trim()
                            val d = src.argsTemplate.optString("desc").trim()
                            assertTrue("${spec.id}/${src.id} 严禁无标签点击", t.isNotEmpty() || d.isNotEmpty())
                            if (t.isNotEmpty()) assertFalse(safetyPolicy.containsProtectedActionKeyword(t))
                            if (d.isNotEmpty()) assertFalse(safetyPolicy.containsProtectedActionKeyword(d))
                        }
                    }
                }
            }
        }

        // 注入 SkillPack aliases 后，listForBrain 暴露通用准备宏 app_readonly_prepare（合计 23 项）
        val macroDir = File(skillpackDir(), "macros")
        val macroFiles = JSONObject(File(macroDir, "index.json").readText()).getJSONArray("files")
        val rawMacros = (0 until macroFiles.length()).map { JSONObject(File(macroDir, macroFiles.getString(it)).readText()) }
        val genericCatalog = MacroCatalog(rawMacros, pack::isBlockedApp, pack.appAliases)
        val genericListed = genericCatalog.listForBrain()
        assertEquals(23, genericListed.getInt("count"))
        val genericItem = (0 until genericListed.getJSONArray("macros").length())
            .map { genericListed.getJSONArray("macros").getJSONObject(it) }
            .firstOrNull { it.getString("id") == MacroCatalog.GENERIC_READONLY_PREPARE_ID }
        assertNotNull("listForBrain 必须包含 app_readonly_prepare", genericItem)
        assertTrue(genericItem!!.getBoolean("readonly"))
        assertEquals("", genericItem.getString("verified"))
        assertEquals("candidate_unverified", genericItem.getString("status"))
        assertTrue(genericItem.getJSONObject("params").getJSONObject("app").getBoolean("required"))
    }

    @Test
    fun `rejects invalid macro contracts, duplicate ids, and illegal optional steps`() {
        val pack = loadPack()
        val base = JSONObject(
            """{"id":"sample_macro","version":1,"app":"小红书","expect_package":"com.xingin.xhs","description":"test","readonly":true,"verified":"","params":{"keyword":{"type":"string","required":true,"min_length":1,"max_length":32}},"steps":[{"id":"s1","tool":"foreground_app","args":{}}]}""",
        )

        fun assertRejected(expectedMsgPart: String, mutator: (JSONObject) -> Unit) {
            val copy = JSONObject(base.toString()).also(mutator)
            try {
                MacroContract.parseMacroSpec(copy, pack::isBlockedApp)
                fail("预期抛 IllegalArgumentException($expectedMsgPart)")
            } catch (e: IllegalArgumentException) {
                assertTrue("消息未含 $expectedMsgPart：${e.message}", expectedMsgPart.isEmpty() || e.message?.contains(expectedMsgPart) == true)
            }
        }

        assertRejected("黑名单") { it.put("expect_package", "com.eg.android.AlipayGphone") }
        assertRejected("白名单") { it.put("steps", JSONArray().put(JSONObject().put("id", "s1").put("tool", "skill_macro_exec").put("args", JSONObject()))) }
        assertRejected("未声明参数") {
            it.put("steps", JSONArray().put(JSONObject().put("id", "s1").put("tool", "open_uri").put("args", JSONObject().put("uri", "xhsdiscover://search?q={{missing}}"))))
        }
        assertRejected("steps") { it.put("steps", JSONArray()) }
        assertRejected("verified") { it.put("verified", "2026/11/24") }
        assertRejected("未引用") {
            it.put("steps", JSONArray().put(JSONObject().put("id", "s1").put("tool", "ui_action").put("args", JSONObject().put("ref", "e1").put("action", "click")).put("skip_if_ref_missing", true)))
        }
        assertRejected("未由前序步骤 save_ref 声明") {
            it.put("steps", JSONArray().put(JSONObject().put("id", "s1").put("tool", "ui_action").put("args", JSONObject().put("ref", "{{ref:missing}}").put("action", "click")).put("skip_if_ref_missing", true)))
        }
        try {
            MacroCatalog(listOf(base, JSONObject(base.toString())), pack::isBlockedApp)
            fail("重复宏 id 必须被拒绝")
        } catch (e: IllegalArgumentException) {
            assertTrue(e.message?.contains("重复宏定义") == true)
        }

        // optional 白名单：允许 wait_for(idle|text_appears) 与 ui_find；拒绝其余工具/条件/capture_as_final_snapshot
        val validOptional = JSONArray()
            .put(JSONObject().put("id", "w1").put("tool", "wait_for").put("args", JSONObject().put("condition", "idle").put("timeout_ms", 1000)).put("optional", true))
            .put(JSONObject().put("id", "w2").put("tool", "wait_for").put("args", JSONObject().put("condition", "text_appears").put("text", "暂不开启").put("timeout_ms", 1000)).put("optional", true))
            .put(JSONObject().put("id", "f1").put("tool", "ui_find").put("args", JSONObject().put("text", "暂不开启")).put("optional", true))
        val parsed = MacroContract.parseMacroSpec(JSONObject(base.toString()).put("params", JSONObject()).put("steps", validOptional), pack::isBlockedApp)
        assertTrue(parsed.steps.size == 3 && parsed.steps.all { it.optional })

        for (badStep in listOf(
            JSONObject().put("id", "bad_launch").put("tool", "app_launch").put("args", JSONObject().put("name", "哔哩哔哩")).put("optional", true),
            JSONObject().put("id", "bad_uri").put("tool", "open_uri").put("args", JSONObject().put("uri", "bilibili://home")).put("optional", true),
            JSONObject().put("id", "bad_action").put("tool", "ui_action").put("args", JSONObject().put("ref", "e1").put("action", "click")).put("optional", true),
            JSONObject().put("id", "bad_fg").put("tool", "wait_for").put("args", JSONObject().put("condition", "app_foreground").put("package", "tv.danmaku.bili")).put("optional", true),
            JSONObject().put("id", "bad_gone").put("tool", "wait_for").put("args", JSONObject().put("condition", "text_gone").put("text", "广告")).put("optional", true),
            JSONObject().put("id", "bad_final").put("tool", "ui_find").put("args", JSONObject().put("text", "暂不开启")).put("optional", true).put("capture_as_final_snapshot", true),
        )) {
            assertRejected("") { it.put("params", JSONObject()).put("steps", JSONArray().put(badStep)) }
        }
    }
}
