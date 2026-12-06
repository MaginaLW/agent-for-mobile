package dev.magina.gateway.a11y

import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.core.IntentReadbackChannel
import dev.magina.gateway.core.Level
import dev.magina.gateway.core.RiskTier
import dev.magina.gateway.core.SafetyContext
import dev.magina.gateway.core.SafetyDecision
import dev.magina.gateway.core.SafetyGate
import dev.magina.gateway.core.SafetyPolicy
import dev.magina.gateway.core.SafetyTarget
import dev.magina.gateway.mcp.parseConversationTitleElements
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** 可点击容器子树标签聚合、安全门联动及会话标题识别策略单测。 */
class SubtreeAndTitlePolicyTest {
    private fun clickArgs() = JSONObject().put("action", "click").put("ref", "e1")
    private fun ctx(label: String) = SafetyContext(
        "com.xingin.xhs", ".MainActivity", 10L,
        target = SafetyTarget("e1", label, "", "[0,0][200,80]", "a11y"),
    )

    private fun titleEl(
        text: String, desc: String = "", source: String = "a11y", conf: Double? = null,
        left: Int = 450, top: Int = 60, right: Int = 650, bottom: Int = 110,
    ) = ConversationTitleElement(text, desc, source, conf, left, top, right, bottom)

    @Test
    fun `SubtreeLabelPolicy aggregates clean clickable containers and rejects unsafe or nested interactive trees`() {
        val cart = SubtreeLabelNode(isClickable = true, children = listOf(
            SubtreeLabelNode(desc = "购物车"),
            SubtreeLabelNode(children = listOf(SubtreeLabelNode(text = "  3  "), SubtreeLabelNode(text = "购物车"))),
        ))
        assertEquals("购物车 3", SubtreeLabelPolicy.aggregate(cart))
        assertEquals("长按菜单", SubtreeLabelPolicy.aggregate(SubtreeLabelNode(isLongClickable = true, children = listOf(SubtreeLabelNode(text = "长按菜单")))))
        assertEquals("", SubtreeLabelPolicy.aggregate(SubtreeLabelNode(isClickable = true)))

        // 兄弟节点不借用；自有文本/desc/editable/不可点击/不可见容器拒绝
        val pureIcon = SubtreeLabelNode(isClickable = true)
        assertEquals("", SubtreeLabelPolicy.aggregate(SubtreeLabelNode(children = listOf(pureIcon, SubtreeLabelNode(text = "发送")))))
        listOf(
            SubtreeLabelNode(isClickable = true, text = "关闭", children = listOf(SubtreeLabelNode(text = "子"))),
            SubtreeLabelNode(isClickable = true, desc = "关闭", children = listOf(SubtreeLabelNode(text = "子"))),
            SubtreeLabelNode(isClickable = true, isEditable = true, children = listOf(SubtreeLabelNode(text = "子"))),
            SubtreeLabelNode(isClickable = false, children = listOf(SubtreeLabelNode(text = "子"))),
            SubtreeLabelNode(isClickable = true, isVisibleToUser = false, children = listOf(SubtreeLabelNode(text = "子"))),
        ).forEach { assertEquals("", SubtreeLabelPolicy.aggregate(it)) }

        // 含可点击/可长按/可勾选/可编辑子节点的容器全部拒绝
        listOf(
            SubtreeLabelNode(isClickable = true, children = listOf(SubtreeLabelNode(text = "笔记"), SubtreeLabelNode(isClickable = true, desc = "点赞"))),
            SubtreeLabelNode(isClickable = true, children = listOf(SubtreeLabelNode(text = "笔记"), SubtreeLabelNode(isLongClickable = true, desc = "收藏"))),
            SubtreeLabelNode(isClickable = true, children = listOf(SubtreeLabelNode(text = "条款"), SubtreeLabelNode(isCheckable = true))),
            SubtreeLabelNode(isClickable = true, children = listOf(SubtreeLabelNode(text = "搜索"), SubtreeLabelNode(isEditable = true))),
            SubtreeLabelNode(isClickable = true, children = listOf(SubtreeLabelNode(text = "超长".repeat(30)), SubtreeLabelNode(children = listOf(SubtreeLabelNode(isClickable = true, desc = "点赞"))))),
        ).forEach { assertEquals("", SubtreeLabelPolicy.aggregate(it)) }

        // 深度、长度、节点数上限与不可见子节点过滤
        val deep = SubtreeLabelNode(isClickable = true, children = listOf(SubtreeLabelNode(children = listOf(
            SubtreeLabelNode(text = "第二层"), SubtreeLabelNode(children = listOf(SubtreeLabelNode(text = "第三层"))),
        ))))
        assertEquals("第二层", SubtreeLabelPolicy.aggregate(deep, maxDepth = 2))
        assertEquals("第二层 第三层", SubtreeLabelPolicy.aggregate(deep, maxDepth = 3))
        assertEquals("一二三四五", SubtreeLabelPolicy.aggregate(SubtreeLabelNode(isClickable = true, children = listOf(SubtreeLabelNode(text = "一二三四五六七八九十"))), maxLength = 5))
        assertEquals("", SubtreeLabelPolicy.aggregate(SubtreeLabelNode(isClickable = true, children = (1..10).map { SubtreeLabelNode(text = "项$it") }), maxScanNodes = 5))
        assertEquals("可见文案", SubtreeLabelPolicy.aggregate(SubtreeLabelNode(isClickable = true, children = listOf(
            SubtreeLabelNode(isVisibleToUser = false, text = "隐藏", children = listOf(SubtreeLabelNode(text = "深层隐藏"))),
            SubtreeLabelNode(isVisibleToUser = true, text = "可见文案"),
        ))))
    }

    @Test
    fun `SubtreeLabelPolicy integrates with SafetyGate for pure icon, danger, send, sensitive, and safe nodes`() {
        val policy = SafetyPolicy(sensitiveTargets = listOf("机密联系人"))
        fun assertBlockedOnReject(label: String, expectedTier: RiskTier) {
            val d = policy.assess("ui_action", Level.W, clickArgs(), ctx(label))
            assertTrue(d is SafetyDecision.ConfirmationRequired && d.riskTier == expectedTier)
            var executed = 0
            val gate = SafetyGate(policy, confirmer = { false }, contextProvider = { ctx(label) }, onExecutionFailure = {})
            assertEquals(ErrorCode.E_BLOCKED, assertThrows(GatewayError::class.java) {
                gate.execute("ui_action", Level.W, clickArgs()) { _, _ -> executed++; JSONObject() }
            }.code)
            assertEquals(0, executed)
        }

        // 纯图标与嵌套交互容器保持空标签 -> 走 I 级确认
        assertBlockedOnReject(SubtreeLabelPolicy.aggregate(SubtreeLabelNode(isClickable = true)), RiskTier.IRREVERSIBLE)
        assertBlockedOnReject(SubtreeLabelPolicy.aggregate(SubtreeLabelNode(isClickable = true, children = listOf(SubtreeLabelNode(text = "普通商品"), SubtreeLabelNode(isClickable = true, desc = "收藏")))), RiskTier.IRREVERSIBLE)
        // I 级危险词 & II 级发送词
        assertBlockedOnReject(SubtreeLabelPolicy.aggregate(SubtreeLabelNode(isClickable = true, children = listOf(SubtreeLabelNode(text = "账户管理"), SubtreeLabelNode(text = "删除")))), RiskTier.IRREVERSIBLE)
        assertBlockedOnReject(SubtreeLabelPolicy.aggregate(SubtreeLabelNode(isClickable = true, children = listOf(SubtreeLabelNode(desc = "立即发送")))), RiskTier.RETRACTABLE)
        // 敏感黑名单直拒 & 普通标签放行
        val sens = SubtreeLabelPolicy.aggregate(SubtreeLabelNode(isClickable = true, children = listOf(SubtreeLabelNode(text = "联系 机密联系人"))))
        assertTrue(policy.assess("ui_action", Level.W, clickArgs(), ctx(sens)) is SafetyDecision.Blocked)
        val safe = SubtreeLabelPolicy.aggregate(SubtreeLabelNode(isClickable = true, children = listOf(SubtreeLabelNode(text = "文件传输助手"))))
        assertTrue(policy.assess("ui_action", Level.W, clickArgs(), ctx(safe)) is SafetyDecision.Allowed)
    }

    @Test
    fun `ConversationTitlePolicy prefers a11y, supports landscape right pane, filters noise, and parses pane filter`() {
        val a11yPref = ConversationTitlePolicy.readTitle(
            listOf(titleEl("文件传输助手", source = "a11y"), titleEl("文件传输助手8", source = "ocr", conf = 0.88)),
            0, 0, 1080, 2400, false,
        )
        assertEquals("文件传输助手", a11yPref?.label)
        assertEquals(IntentReadbackChannel.A11Y, a11yPref?.channel)

        val rightPane = ConversationTitlePolicy.readTitle(
            listOf(
                titleEl("微信", source = "ocr", conf = 0.90, left = 400, top = 50, right = 520, bottom = 100),
                titleEl("文件传输助手", source = "ocr", conf = 0.56, left = 1780, top = 60, right = 2020, bottom = 120),
            ),
            1000, 0, 1800, 1800, false,
        )
        assertEquals("文件传输助手", rightPane?.label)
        assertEquals(IntentReadbackChannel.OCR, rightPane?.channel)

        val clean = ConversationTitlePolicy.readTitle(
            listOf(titleEl("22:45", source = "ocr", conf = 0.95), titleEl("1.2MB/s", source = "ocr", conf = 0.95), titleEl("95%", source = "ocr", conf = 0.95), titleEl("产品讨论群", source = "ocr", conf = 0.50)),
            0, 0, 1080, 2400, false,
        )
        assertEquals("产品讨论群", clean?.label)
        assertNull(ConversationTitlePolicy.readTitle(listOf(titleEl("产品讨论群", source = "ocr", conf = 0.44)), 0, 0, 1080, 2400, false))
        assertNull(ConversationTitlePolicy.readTitle(listOf(titleEl("张三", left = 420, right = 500), titleEl("李四", left = 560, right = 660)), 0, 0, 1080, 2400, false))
        assertNull(ConversationTitlePolicy.readTitle(listOf(titleEl("文件传输助手")), 0, 0, 1080, 2400, true))

        val snap = JSONObject().put("elements", JSONArray()
            .put(JSONObject().put("text", "左标题").put("desc", "").put("source", "ocr").put("confidence", 0.8).put("pane", "left").put("bounds", JSONArray(listOf(100, 50, 200, 90))))
            .put(JSONObject().put("text", "右标题").put("desc", "").put("source", "ocr").put("confidence", 0.8).put("pane", "right").put("bounds", JSONArray(listOf(1500, 50, 1700, 90)))))
        assertEquals(listOf("右标题"), parseConversationTitleElements(snap, paneFilter = "right").map { it.text })
    }
}
