package dev.magina.gateway.ui

import dev.magina.gateway.core.AuditDaySummary
import dev.magina.gateway.core.AuditFilter
import dev.magina.gateway.core.AuditPage
import dev.magina.gateway.core.AuditRecord
import dev.magina.gateway.core.SkillPack
import dev.magina.gateway.macro.MacroCatalog
import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class GatewayDashboardModelTest {

    @Test
    fun `maskToken, formatHealthSummary, buildMacroCards, and buildSkillPackOverview format dashboard panels`() {
        val sample = "a1b2c3d4".repeat(4)
        assertEquals("a1b2••••••••c3d4", GatewayDashboardModel.maskToken(sample))
        assertEquals("••••••••", GatewayDashboardModel.maskToken("short"))
        assertEquals("••••••••", GatewayDashboardModel.maskToken(""))

        val health = GatewayDashboardModel.formatHealthSummary(
            GatewayHealthSnapshot(
                "0.2.0-m3", 8848, true, "已开启", listOf("a11y", "ime", "overlay", "ocr"), 3,
                "com.xingin.xhs / .MainActivity", "single", false,
                listOf(
                    PermissionCheckItem("a11y", "无障碍服务", true, true, ""),
                    PermissionCheckItem("overlay", "悬浮窗", false, true, "去设置开启"),
                    PermissionCheckItem("battery", "电池白名单", false, false, "建议放行"),
                ),
            ),
        )
        for (part in listOf("执行网关 0.2.0-m3", "运行中 ✅", "审计写盘告警：累计失败 3 次", "缺失核心 1 项 / 总缺失 2 项", "⚠ 悬浮窗（必需缺失）：去设置开启")) {
            assertTrue(health.contains(part))
        }

        val catalog = MacroCatalog(
            listOf(
                JSONObject("""{"id":"jd_readonly_prepare","version":1,"app":"京东","expect_package":"com.jingdong.app.mall","description":"d","readonly":true,"verified":"","params":{},"steps":[{"id":"s1","tool":"app_launch","args":{"name":"京东"}}]}"""),
                JSONObject("""{"id":"xhs_search_prepare","version":1,"app":"小红书","expect_package":"com.xingin.xhs","description":"d","readonly":true,"verified":"2026-11-25","params":{"keyword":{"type":"string","required":true,"min_length":1,"max_length":64}},"steps":[{"id":"s1","tool":"foreground_app","args":{}},{"id":"s2","tool":"open_uri","args":{"uri":"xhsdiscover://search/result?keyword={{keyword|urlencode}}"}},{"id":"s3","tool":"ui_snapshot","args":{"scope":"full"}}]}"""),
            ),
        ) { false }
        val cards = GatewayDashboardModel.buildMacroCards(catalog.all())
        assertEquals(listOf("xhs_search_prepare", "jd_readonly_prepare"), cards.map { it.id })
        assertTrue(cards[0].isVerified && !cards[1].isVerified)
        assertEquals("keyword(必填, 1..64字)", cards[0].paramsSummary)
        assertEquals("foreground_app → open_uri → ui_snapshot", cards[0].stepToolsFlow)
        assertEquals("无参数", cards[1].paramsSummary)

        var cursor: File? = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        val dir = generateSequence(cursor) { it.parentFile }
            .flatMap { sequenceOf(File(it, "gateway/src/main/assets/skillpack"), File(it, "app/gateway/src/main/assets/skillpack")) }
            .first(File::isDirectory)
        val skills = SkillPack(JSONObject(File(dir, "apps.json").readText()), JSONObject(File(dir, "deeplinks.json").readText()), JSONObject(File(dir, "safety.json").readText()))
        val overview = GatewayDashboardModel.buildSkillPackOverview(skills)
        assertTrue(overview.contains("App 别名：${skills.appAliases.size} 个"))
        assertTrue(overview.contains("xhsdiscover://search/result") && overview.contains("com.eg.android.AlipayGphone"))
    }

    @Test
    fun `formatAuditPage and formatAuditStatusStrip render daily stats and empty fallback`() {
        val page = AuditPage(
            "20261126", listOf("20261126", "20261125"),
            AuditDaySummary("20261126", 10, 9, 1, 2, 4, 1),
            listOf(AuditRecord("2026-11-26T22:00:00.000", "a-000010", "skill_macro_exec", "OK", "macro", 3500, "", "name=taobao_orders_prepare", false, false, false)),
        )
        val rendered = GatewayDashboardModel.formatAuditPage(page, AuditFilter.ALL)
        for (part in listOf("日期：20261126（共 2 天记录）", "总 10 | OK 9 | 失败 1 | 安全 2 | 宏子步 4", "已容错跳过损坏行：1 行", "a-000010 [22:00:00.000] skill_macro_exec → OK (3500ms, macro)")) {
            assertTrue(rendered.contains(part))
        }

        assertEquals("当日暂无审计记录", GatewayDashboardModel.formatAuditStatusStrip(AuditPage(null, emptyList(), null, emptyList())))
        assertEquals("当日暂无审计记录", GatewayDashboardModel.formatAuditStatusStrip(AuditPage("20261205", listOf("20261205"), AuditDaySummary("20261205", 0, 0, 0, 0, 0, 1), emptyList())))
        assertEquals(
            "当日(20261205)：总 42 | 成功率 95.2% | 宏 3/子步 18 | 安全 1 | 失败 2（主要：E_TIMEOUT）",
            GatewayDashboardModel.formatAuditStatusStrip(AuditPage("20261205", listOf("20261205"), AuditDaySummary("20261205", 42, 40, 2, 1, 18, 0, 3, "E_TIMEOUT"), emptyList())),
        )
        assertEquals(
            "当日(20261205)：总 5 | 成功率 100.0% | 宏 1/子步 2 | 安全 0 | 失败 0",
            GatewayDashboardModel.formatAuditStatusStrip(AuditPage("20261205", listOf("20261205"), AuditDaySummary("20261205", 5, 5, 0, 0, 2, 0, 1, null), emptyList())),
        )
    }
}
