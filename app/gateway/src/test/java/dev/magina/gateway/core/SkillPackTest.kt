package dev.magina.gateway.core

import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SkillPackTest {

    private fun findFile(pathFromApp: String): File {
        var cursor: File? = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        while (cursor != null) {
            listOf(File(cursor, pathFromApp), File(cursor, "app/$pathFromApp")).firstOrNull(File::isFile)?.let { return it }
            cursor = cursor.parentFile
        }
        error("找不到 $pathFromApp")
    }

    private fun loadPack() = SkillPack(
        JSONObject(findFile("gateway/src/main/assets/skillpack/apps.json").readText()),
        JSONObject(findFile("gateway/src/main/assets/skillpack/deeplinks.json").readText()),
        JSONObject(findFile("gateway/src/main/assets/skillpack/safety.json").readText()),
    )

    @Test
    fun `manifest queries match apps aliases exactly and forbid QUERY_ALL_PACKAGES`() {
        val manifest = findFile("gateway/src/main/AndroidManifest.xml")
        val aliases = JSONObject(findFile("gateway/src/main/assets/skillpack/apps.json").readText()).getJSONObject("aliases")
        val expectedPkgs = aliases.keys().asSequence().map(aliases::getString).toSet()
        val ns = "http://schemas.android.com/apk/res/android"
        val doc = DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }.newDocumentBuilder().parse(manifest)
        val perms = (0 until doc.getElementsByTagName("uses-permission").length).map {
            doc.getElementsByTagName("uses-permission").item(it).attributes.getNamedItemNS(ns, "name").nodeValue
        }.toSet()
        val queried = (0 until doc.getElementsByTagName("package").length).map {
            doc.getElementsByTagName("package").item(it).attributes.getNamedItemNS(ns, "name").nodeValue
        }.toSet()
        assertFalse("android.permission.QUERY_ALL_PACKAGES" in perms)
        assertEquals(expectedPkgs, queried)
    }

    @Test
    fun `safety asset blocks alipay, configures action_confirm_words, and outbound guard enforces blacklist`() {
        val pack = loadPack()
        assertEquals("com.eg.android.AlipayGphone", pack.appAliases["支付宝"])
        assertTrue(pack.isBlockedApp("com.eg.android.AlipayGphone"))
        assertTrue(pack.actionConfirmWords.containsAll(listOf("确认", "确定", "提交", "下单")))

        val err = runCatching { ensureTargetPackageAllowed("com.eg.android.AlipayGphone", pack::isBlockedApp) }.exceptionOrNull() as? GatewayError
        assertEquals(ErrorCode.E_BLOCKED, err?.code)
        ensureTargetPackageAllowed("com.xingin.xhs", pack::isBlockedApp)
    }

    @Test
    fun `deeplinks, app_guides, excluded apps, and lookupForBrain satisfy contract invariants`() {
        val pack = loadPack()
        val registered = pack.appAliases.values.toSet()
        val dateRe = Regex("""^\d{4}-\d{2}-\d{2}$""")
        assertEquals(pack.deeplinks.size, pack.deeplinks.map { it.prefix }.toSet().size)
        for (dl in pack.deeplinks) {
            assertTrue(dl.prefix.isNotBlank() && dl.expectPackage in registered && !pack.isBlockedApp(dl.expectPackage))
            assertTrue(dl.verified.isEmpty() || dateRe.matches(dl.verified))
        }
        val byPrefix = pack.deeplinks.associateBy { it.prefix }
        assertEquals("2026-07-16", byPrefix["xhsdiscover://search/result"]?.verified)
        assertEquals("2026-12-05", byPrefix["taobao://s.taobao.com"]?.verified)
        for (cand in listOf("xhsdiscover://", "taobao://", "openapp.jdmobile://", "openapp.jdmobile://virtual", "tmall://")) {
            assertEquals("", byPrefix[cand]?.verified)
        }
        assertEquals("xhsdiscover://search/result", pack.matchDeeplink("xhsdiscover://search/result?keyword=tokyo")?.prefix)
        assertEquals("openapp.jdmobile://virtual", pack.matchDeeplink("openapp.jdmobile://virtual?params=%7B%7D")?.prefix)
        assertEquals("taobao://s.taobao.com", pack.matchDeeplink("taobao://s.taobao.com?q=test")?.prefix)
        assertEquals("taobao://", pack.matchDeeplink("taobao://home")?.prefix)
        assertNull(pack.matchDeeplink("https://example.invalid/path"))

        val expectedGuides = setOf(
            "com.xingin.xhs", "com.jingdong.app.mall", "com.taobao.taobao", "com.android.settings",
            "com.vivo.gallery", "tv.danmaku.bili", "com.android.BBKClock", "com.bbk.calendar",
            "com.android.notes", "com.android.filemanager", "com.android.bbkcalculator", "com.vivo.weather",
            "com.android.bbksoundrecorder", "com.vivo.browser", "com.android.bbkmusic", "com.ss.android.ugc.aweme",
        )
        assertTrue(pack.appGuides.keys.containsAll(expectedGuides))
        for (ex in listOf("快手", "知乎", "微博")) assertFalse(ex in pack.appAliases)
        for (exPkg in listOf("com.smile.gifmaker", "com.kuaishou.nebula", "com.zhihu.android", "com.sina.weibo", "com.ss.android.ugc.trill")) {
            assertFalse(exPkg in registered || exPkg in pack.appGuides)
        }
        val dy = pack.appGuides.getValue("com.ss.android.ugc.aweme")
        assertTrue("手机号登录" in dy.loginWallKeywords && "请先登录" in dy.loginWallKeywords && "登录" !in dy.loginWallKeywords)
        val dyRules = dy.readonlyRules.joinToString("\n")
        for (act in listOf("双击", "点赞", "收藏", "关注", "评论", "私信", "分享", "打赏")) assertTrue(dyRules.contains(act))
        for ((pkg, g) in pack.appGuides) {
            assertTrue(pkg in registered && g.preGuards.isNotEmpty() && g.readonlyRules.isNotEmpty())
            val txt = (g.preGuards + g.postLaunchGuards + g.readonlyRules).joinToString("\n")
            assertFalse(txt.contains("绕过确认") || txt.contains("自动代登录"))
        }
        assertTrue(pack.findUnreliableSettingsAction("android.settings.BLUETOOTH_SETTINGS")!!.fallback.contains("app_launch"))

        val all = pack.lookupForBrain(null)
        assertTrue(all.getBoolean("matched") && all.getJSONArray("deeplinks").length() >= 7 && !all.toString().contains("\"token\""))
        for ((query, pkg) in listOf(
            "com.taobao.taobao" to "com.taobao.taobao", "小红书" to "com.xingin.xhs", "哔哩哔哩" to "tv.danmaku.bili",
            "相册" to "com.vivo.gallery", "闹钟时钟" to "com.android.BBKClock", "天气" to "com.vivo.weather",
            "录音机" to "com.android.bbksoundrecorder", "浏览器" to "com.vivo.browser", "音乐" to "com.android.bbkmusic", "抖音" to "com.ss.android.ugc.aweme",
        )) {
            val res = pack.lookupForBrain(query)
            assertTrue(res.getBoolean("matched") && !res.getBoolean("blocked") && res.getString("package") == pkg)
        }
        val alipay = pack.lookupForBrain("支付宝")
        assertTrue(alipay.getBoolean("matched") && alipay.getBoolean("blocked") && alipay.getString("package") == "com.eg.android.AlipayGphone")
        val unknown = pack.lookupForBrain("不存在的应用")
        assertFalse(unknown.getBoolean("matched"))
        assertTrue(unknown.has("available_aliases"))
    }
}
