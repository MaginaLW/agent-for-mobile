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
        val aliasPkgList = aliases.keys().asSequence().map(aliases::getString).toList()
        val expectedPkgs = aliasPkgList.toSet()
        assertEquals("aliases 不得重复映射同一包名", expectedPkgs.size, aliasPkgList.size)
        assertEquals(40, expectedPkgs.size)
        val ns = "http://schemas.android.com/apk/res/android"
        val doc = DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }.newDocumentBuilder().parse(manifest)
        val perms = (0 until doc.getElementsByTagName("uses-permission").length).map {
            doc.getElementsByTagName("uses-permission").item(it).attributes.getNamedItemNS(ns, "name").nodeValue
        }.toSet()
        val queriedList = (0 until doc.getElementsByTagName("package").length).map {
            doc.getElementsByTagName("package").item(it).attributes.getNamedItemNS(ns, "name").nodeValue
        }
        val queried = queriedList.toSet()
        assertEquals("AndroidManifest.xml <queries> 不得存在重复包名", queried.size, queriedList.size)
        assertFalse("android.permission.QUERY_ALL_PACKAGES" in perms)
        assertEquals(expectedPkgs, queried)
    }

    @Test
    fun `safety asset blocks alipay and high-risk credential or remote packages, configures action_confirm_words, and outbound guard enforces blacklist`() {
        val pack = loadPack()
        assertEquals("com.eg.android.AlipayGphone", pack.appAliases["支付宝"])
        assertTrue(pack.isBlockedApp("com.eg.android.AlipayGphone"))
        assertTrue(pack.actionConfirmWords.containsAll(listOf("确认", "确定", "提交", "下单")))

        val newlyBlocked = listOf(
            "com.google.android.apps.authenticator2",
            "com.v2ray.ang",
            "com.netease.uuremote",
            "com.vivo.remotecontrol",
            "com.valvesoftware.android.steam.community",
        )
        for (pkg in listOf("com.eg.android.AlipayGphone") + newlyBlocked) {
            assertTrue("黑名单必须拦截 $pkg", pack.isBlockedApp(pkg))
            val err = runCatching { ensureTargetPackageAllowed(pkg, pack::isBlockedApp) }.exceptionOrNull() as? GatewayError
            assertEquals(ErrorCode.E_BLOCKED, err?.code)
        }
        for (pkg in newlyBlocked) {
            assertFalse("高危禁区不得登记 aliases：$pkg", pkg in pack.appAliases.values)
            assertFalse("高危禁区不得登记 app_guides：$pkg", pkg in pack.appGuides)
        }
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

        val verifiedTabletPkgs = setOf(
            "com.youku.phone", "air.tv.douyu.android", "com.android.chrome", "com.bbk.appstore",
            "com.google.android.youtube", "com.android.vending", "com.reddit.frontpage",
            "com.github.android", "com.twitter.android", "com.midea.ai.appliances",
            "com.google.android.googlequicksearchbox", "com.google.android.apps.maps",
            "com.ss.android.ugc.trill", "com.quark.browser", "com.dragon.read",
            "com.vivo.translator", "com.phoenix.read", "com.vivo.vhome",
            "com.autonavi.minimap", "com.chaozh.iReader", "com.netease.cloudmusic",
        )
        assertEquals(21, verifiedTabletPkgs.size)
        val newTabletPkgs = verifiedTabletPkgs
        val expectedGuides = setOf(
            "com.xingin.xhs", "com.jingdong.app.mall", "com.taobao.taobao", "com.android.settings",
            "com.vivo.gallery", "tv.danmaku.bili", "com.android.BBKClock", "com.bbk.calendar",
            "com.android.notes", "com.android.filemanager", "com.android.bbkcalculator", "com.vivo.weather",
            "com.android.bbksoundrecorder", "com.vivo.browser", "com.android.bbkmusic", "com.ss.android.ugc.aweme",
        ) + newTabletPkgs
        assertTrue(pack.appGuides.keys.containsAll(expectedGuides))
        assertTrue(registered.containsAll(newTabletPkgs))
        for (aliasKey in pack.appAliases.keys) {
            assertFalse("别名不得遮蔽任何已登记包名：$aliasKey", aliasKey in registered)
        }
        // 非法日历日期（如 2026-02-31）必须在装配期被拒绝
        val badAppsJson = JSONObject(findFile("gateway/src/main/assets/skillpack/apps.json").readText())
        badAppsJson.getJSONObject("app_guides").getJSONObject("com.netease.cloudmusic").put("verified", "2026-02-31")
        assertTrue(runCatching {
            SkillPack(
                badAppsJson,
                JSONObject(findFile("gateway/src/main/assets/skillpack/deeplinks.json").readText()),
                JSONObject(findFile("gateway/src/main/assets/skillpack/safety.json").readText()),
            )
        }.exceptionOrNull() is IllegalArgumentException)
        for (pkg in verifiedTabletPkgs) {
            assertEquals("PA2553 实测通过的平板 App 须标记 2026-12-06：$pkg", "2026-12-06", pack.appGuides.getValue(pkg).verified)
        }
        for (ex in listOf("快手", "知乎", "微博", "拼多多", "闲鱼", "美团", "淘宝闪购", "QQ", "Telegram", "WhatsApp", "Gmail", "相机", "联系人")) {
            assertFalse(ex in pack.appAliases)
        }
        for (exPkg in listOf(
            "com.smile.gifmaker", "com.kuaishou.nebula", "com.zhihu.android", "com.sina.weibo",
            "com.xunmeng.pinduoduo", "com.taobao.idlefish", "com.sankuai.meituan", "me.ele",
            "com.tencent.mobileqq", "org.telegram.messenger", "com.whatsapp", "com.google.android.gm",
            "com.android.camera", "com.android.contacts",
        )) {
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
        assertEquals("index_only", all.getString("app_guides_mode"))
        assertFalse("空查询必须返回紧凑索引，不得包含 readonly_rules", all.toString().contains("\"readonly_rules\""))
        assertTrue("空查询应保持紧凑体积：实际 ${all.toString().length}", all.toString().length < 8192)
        for ((query, pkg) in listOf(
            "com.taobao.taobao" to "com.taobao.taobao", "小红书" to "com.xingin.xhs", "哔哩哔哩" to "tv.danmaku.bili",
            "相册" to "com.vivo.gallery", "闹钟时钟" to "com.android.BBKClock", "天气" to "com.vivo.weather",
            "录音机" to "com.android.bbksoundrecorder", "浏览器" to "com.vivo.browser", "音乐" to "com.android.bbkmusic", "抖音" to "com.ss.android.ugc.aweme",
        )) {
            val res = pack.lookupForBrain(query)
            assertTrue(res.getBoolean("matched") && !res.getBoolean("blocked") && res.getString("package") == pkg)
        }
        val netease = pack.lookupForBrain("网易云音乐")
        assertTrue(netease.getBoolean("matched") && !netease.getBoolean("blocked"))
        assertEquals("com.netease.cloudmusic", netease.getString("package"))
        assertEquals("2026-12-06", netease.getJSONObject("app_guide").getString("verified"))
        assertEquals("verified", netease.getJSONObject("app_guide").getString("status"))
        assertTrue(netease.getJSONObject("app_guide").getJSONArray("readonly_rules").length() >= 1)
        val candidateAppsJson = JSONObject(findFile("gateway/src/main/assets/skillpack/apps.json").readText())
        candidateAppsJson.getJSONObject("app_guides").getJSONObject("com.netease.cloudmusic").put("verified", "")
        val candidatePack = SkillPack(
            candidateAppsJson,
            JSONObject(findFile("gateway/src/main/assets/skillpack/deeplinks.json").readText()),
            JSONObject(findFile("gateway/src/main/assets/skillpack/safety.json").readText()),
        )
        val candidateNetease = candidatePack.lookupForBrain("网易云音乐")
        assertTrue(candidateNetease.getBoolean("matched") && !candidateNetease.getBoolean("blocked"))
        assertEquals("com.netease.cloudmusic", candidateNetease.getString("package"))
        assertEquals("", candidateNetease.getJSONObject("app_guide").getString("verified"))
        assertEquals("candidate_unverified", candidateNetease.getJSONObject("app_guide").getString("status"))
        assertTrue(candidateNetease.getJSONObject("app_guide").getJSONArray("readonly_rules").length() >= 1)
        val youku = pack.lookupForBrain("优酷视频")
        assertTrue(youku.getBoolean("matched") && !youku.getBoolean("blocked"))
        assertEquals("com.youku.phone", youku.getString("package"))
        assertEquals("2026-12-06", youku.getJSONObject("app_guide").getString("verified"))
        assertEquals("verified", youku.getJSONObject("app_guide").getString("status"))
        val tiktok = pack.lookupForBrain("TikTok")
        assertTrue(tiktok.getBoolean("matched") && !tiktok.getBoolean("blocked"))
        assertEquals("com.ss.android.ugc.trill", tiktok.getString("package"))
        assertEquals("2026-12-06", tiktok.getJSONObject("app_guide").getString("verified"))
        assertEquals("verified", tiktok.getJSONObject("app_guide").getString("status"))
        val vhome = pack.lookupForBrain("智慧生活")
        assertTrue(vhome.getBoolean("matched") && !vhome.getBoolean("blocked"))
        assertEquals("com.vivo.vhome", vhome.getString("package"))
        assertEquals("2026-12-06", vhome.getJSONObject("app_guide").getString("verified"))
        assertEquals("verified", vhome.getJSONObject("app_guide").getString("status"))
        val amap = pack.lookupForBrain("高德地图")
        assertTrue(amap.getBoolean("matched") && !amap.getBoolean("blocked"))
        assertEquals("com.autonavi.minimap", amap.getString("package"))
        assertEquals("2026-12-06", amap.getJSONObject("app_guide").getString("verified"))
        assertEquals("verified", amap.getJSONObject("app_guide").getString("status"))
        val alipay = pack.lookupForBrain("支付宝")
        assertTrue(alipay.getBoolean("matched") && alipay.getBoolean("blocked") && alipay.getString("package") == "com.eg.android.AlipayGphone")
        val unknown = pack.lookupForBrain("不存在的应用")
        assertFalse(unknown.getBoolean("matched"))
        assertTrue(unknown.has("available_aliases"))
    }
}
