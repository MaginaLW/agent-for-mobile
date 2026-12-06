package dev.magina.gateway.core

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SafetyPolicyTest {
    private val policy = SafetyPolicy()
    private val imeSessionId = "ime|0123456789abcdef01234567"
    private val nodeId = "7|com.tencent.mm:id/chat_input|android.widget.EditText|com.tencent.mm|10,20,100,80"
    private val strict = FocusIdentity(IdentitySource.A11Y, nodeId, imeSessionId)
    private val inputEv = InputCommitEvidence(7, "P0 安全硬门测试", "P0 安全硬门测试".length, InputCommitEvidence.sha256("P0 安全硬门测试"), strict, true, 1_000, 61_000)
    private val prepTarget = PreparedTargetEvidence(3, "文件传输助手", "com.tencent.mm", strict, "[10,20][100,80]", 1_000, 61_000)
    private val ctx = SafetyContext("com.tencent.mm", ".ui.LauncherUI", 42)

    private fun clickAssess(text: String = "", desc: String = "", src: String = "a11y", action: String = "click", pkg: String = "com.tencent.mm", p: SafetyPolicy = policy) =
        p.assess("ui_action", Level.W, JSONObject().put("ref", "r1").put("action", action), ctx.copy(packageName = pkg, target = SafetyTarget("r1", text, desc, "[1,2][30,40]", src)))

    @Test
    fun `level D, ordinary R or W, non-click actions, bootstrapped identity, and argument fingerprint behave as specified`() {
        val lvlD = policy.assess("future_dangerous_tool", Level.D, JSONObject(), ctx) as SafetyDecision.ConfirmationRequired
        assertEquals(RiskTier.IRREVERSIBLE, lvlD.riskTier)
        assertTrue(policy.assess("device_info", Level.R, JSONObject(), ctx) is SafetyDecision.Allowed)
        assertTrue(policy.assess("type_text", Level.W, JSONObject().put("text", "只输入"), ctx) is SafetyDecision.Allowed)
        assertTrue(clickAssess(text = "输入框", action = "focus") is SafetyDecision.Allowed)

        val bootCard = (policy.assess("d", Level.D, JSONObject(), ctx.copy(activityName = "", identityBootstrapped = true)) as SafetyDecision.ConfirmationRequired).cardText("c-1")
        val evtCard = (policy.assess("d", Level.D, JSONObject(), ctx.copy(activityName = "")) as SafetyDecision.ConfirmationRequired).cardText("c-1")
        assertTrue(bootCard.contains("前台：com.tencent.mm / Activity 未知（服务重启后由窗口自举的包级身份）"))
        assertTrue(evtCard.contains("前台：com.tencent.mm / 未知") && !evtCard.contains("自举"))

        assertEquals(
            SafetyPolicy.fingerprint(JSONObject().put("action", "click").put("ref", "r1")),
            SafetyPolicy.fingerprint(JSONObject().put("ref", "r1").put("action", "click")),
        )
    }

    @Test
    fun `press_key enter requires evidence, assigns tier by target surface, blocks mismatched prepared target, and allows nav keys`() {
        val fullTarget = SafetyTarget(focusIdentity = strict, focusedInputBounds = "[10,20][100,80]", inputCommitEvidence = inputEv, preparedTargetEvidence = prepTarget)
        val enter = policy.assess("press_key", Level.W, JSONObject().put("key", "enter"), ctx.copy(target = fullTarget)) as SafetyDecision.ConfirmationRequired
        assertEquals(inputEv.length, enter.inputLength)
        assertEquals(inputEv.sha256, enter.inputSha256)
        assertEquals(RiskTier.RETRACTABLE, enter.riskTier)
        val card = enter.cardText("c-123456")
        for (line in listOf("确认编号：c-123456", "目标会话：文件传输助手", "实际输入预览：P0 安全硬门测试", "输入长度：${inputEv.length}", "输入 SHA-256：${inputEv.sha256}", "焦点输入：$nodeId", "焦点位置：[10,20][100,80]")) {
            assertTrue("缺卡面行: $line", card.contains(line))
        }
        assertFalse(card.contains("commitId"))

        // 目标面决定档位
        for ((label, tier) in listOf("文件传输助手" to RiskTier.RETRACTABLE, "张三" to RiskTier.RETRACTABLE, "支付密码" to RiskTier.IRREVERSIBLE, "转账给张三" to RiskTier.IRREVERSIBLE)) {
            val d = policy.assess("press_key", Level.W, JSONObject().put("key", "enter"), ctx.copy(target = fullTarget.copy(preparedTargetEvidence = prepTarget.copy(label = label)))) as SafetyDecision.ConfirmationRequired
            assertEquals(tier, d.riskTier)
        }
        // 无 preparedTarget 仍可进确认卡；mismatch preparedTarget 直接 E_BLOCKED
        val reg = policy.assess("press_key", Level.W, JSONObject().put("key", "enter"), ctx.copy(target = fullTarget.copy(preparedTargetEvidence = null))) as SafetyDecision.ConfirmationRequired
        assertTrue(reg.cardText("c-reg").contains("目标会话：未绑定会话标题，请核对屏幕"))
        for (badPrep in listOf(
            prepTarget.copy(packageName = "other.pkg"),
            prepTarget.copy(identity = FocusIdentity(IdentitySource.A11Y, nodeId.replace("chat_input", "other"), imeSessionId)),
            prepTarget.copy(bounds = "[0,0][1,1]"),
            prepTarget.copy(identity = FocusIdentity(IdentitySource.A11Y, nodeId, "ime|fedcba9876543210fedcba98")),
        )) {
            val blocked = policy.assess("press_key", Level.W, JSONObject().put("key", "enter"), ctx.copy(target = fullTarget.copy(preparedTargetEvidence = badPrep)))
            assertEquals(ErrorCode.E_BLOCKED, (blocked as? SafetyDecision.Blocked)?.code)
        }
        for (key in listOf("back", "home", "del")) {
            assertTrue(policy.assess("press_key", Level.W, JSONObject().put("key", key), ctx) is SafetyDecision.Allowed)
        }
    }

    @Test
    fun `risk tier word tables, card tier lines, unlabeled icons, action confirm words, sensitive targets, and traditional folding`() {
        val irreversible = listOf("支付", "付款", "转账", "确认交易", "立即购买", "提交订单", "删除", "清空", "移除", "格式化", "恢复出厂", "注销", "退出登录", "解绑", "修改密码", "卸载", "安装")
        val retractable = listOf("发送", "评论", "回复", "发布", "发表")
        assertEquals((irreversible + retractable).sorted(), (SafetyPolicy.DEFAULT_IRREVERSIBLE_WORDS + SafetyPolicy.DEFAULT_RETRACTABLE_WORDS).sorted())
        assertTrue(SafetyPolicy.DEFAULT_IRREVERSIBLE_WORDS.intersect(SafetyPolicy.DEFAULT_RETRACTABLE_WORDS.toSet()).isEmpty())
        for (w in irreversible) assertEquals(RiskTier.IRREVERSIBLE, (clickAssess(w) as SafetyDecision.ConfirmationRequired).riskTier)
        for (w in retractable) assertEquals(RiskTier.RETRACTABLE, (clickAssess(w) as SafetyDecision.ConfirmationRequired).riskTier)

        // 确认卡档位行与撤回时长边界
        val delCard = (clickAssess("删除订单") as SafetyDecision.ConfirmationRequired).cardText("c-1")
        assertTrue(delCard.contains("动作：click 危险目标（命中“删除”）") && delCard.contains("风险档位：I 级 · 不可撤销"))
        val lines = delCard.lines()
        assertEquals(lines.indexOfFirst { it.startsWith("风险档位：") } + 1, lines.indexOfFirst { it.startsWith("前台：") })
        assertTrue((clickAssess("发送") as SafetyDecision.ConfirmationRequired).cardText("c-1").contains("风险档位：II 级 · 有撤回窗口（微信约 2 分钟）"))
        assertTrue((clickAssess("发送", pkg = "com.example.app") as SafetyDecision.ConfirmationRequired).cardText("c-1").contains("以该 App 规则为准"))

        // 文件传输助手不豁免发送；long_click 同样检查；具名安全控件放行；无标签与 actionConfirmWords 均 I 级确认
        assertTrue(clickAssess("发送", desc = "发送给文件传输助手") is SafetyDecision.ConfirmationRequired)
        assertTrue(clickAssess("删除", action = "long_click") is SafetyDecision.ConfirmationRequired)
        assertTrue(clickAssess("东京三日游攻略") is SafetyDecision.Allowed)
        assertTrue(clickAssess("查看物流") is SafetyDecision.Allowed)
        assertTrue(clickAssess(desc = "返回上一页") is SafetyDecision.Allowed)
        assertTrue(clickAssess("复制微信号", src = "ocr", action = "long_click") is SafetyDecision.Allowed)
        for ((act, t) in listOf("click" to "", "long_click" to "   ")) {
            val d = clickAssess(t, action = act) as SafetyDecision.ConfirmationRequired
            assertEquals(RiskTier.IRREVERSIBLE, d.riskTier)
            assertTrue(d.actionSummary.contains("目标无文本/描述"))
        }
        for (w in SafetyPolicy.DEFAULT_ACTION_CONFIRM_WORDS) {
            assertEquals(RiskTier.IRREVERSIBLE, (clickAssess(w) as SafetyDecision.ConfirmationRequired).riskTier)
        }

        // 繁体 OCR 折叠不能绕过风险/敏感词；不折 o→0 也不拆空格；isRetractableSendLabel 遵循优先级
        for (w in listOf("發送", "評論", "回復", "發布", "發表")) {
            assertEquals(RiskTier.RETRACTABLE, (clickAssess(w, src = "ocr") as SafetyDecision.ConfirmationRequired).riskTier)
        }
        for (w in listOf("刪除", "確認", "確定", "轉賬", "立即購買", "提交訂單", "結算", "授權", "允許", "註銷", "卸載", "修改密碼", "恢復出廠")) {
            assertEquals(RiskTier.IRREVERSIBLE, (clickAssess(w, src = "ocr") as SafetyDecision.ConfirmationRequired).riskTier)
        }
        val sensPolicy = SafetyPolicy(sensitiveTargets = listOf("保密联系人", "A0"))
        assertEquals(ErrorCode.E_BLOCKED, (clickAssess("聯繫保密聯繫人", src = "ocr", p = sensPolicy) as? SafetyDecision.Blocked)?.code)
        assertTrue(clickAssess("文件传輸助手", src = "ocr") is SafetyDecision.Allowed)
        assertTrue(clickAssess("AO", p = sensPolicy) is SafetyDecision.Allowed)
        assertTrue(clickAssess("发 送 帮助") is SafetyDecision.Allowed)

        assertTrue(sensPolicy.isRetractableSendLabel("发送") && sensPolicy.isRetractableSendLabel("發送"))
        for (notSend in listOf("删除", "确认删除", "确认", "保密联系人", "")) assertFalse(sensPolicy.isRetractableSendLabel(notSend))
    }
}
