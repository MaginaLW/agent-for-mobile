package dev.magina.gateway.core

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ReleasePreparedTargetSafetyTest {
    private val imeId = "ime|0123456789abcdef01234567"
    private val strict = FocusIdentity(IdentitySource.A11Y, "7|com.tencent.mm:id/chat_input|android.widget.EditText|com.tencent.mm|10,20,100,80", imeId)
    private val degraded = FocusIdentity(IdentitySource.IME_ONLY, null, imeId)

    private fun commit(text: String, id: FocusIdentity) =
        InputCommitEvidence(1, text, text.length, InputCommitEvidence.sha256(text), id, true, 1_000, 61_000)

    private fun assessEnter(pkg: String, act: String, target: SafetyTarget) = SafetyPolicy().assess(
        "press_key", Level.W, JSONObject().put("key", "enter"), SafetyContext(pkg, act, 1, target = target),
    )

    @Test
    fun `release enter opens confirmation card with explicit unverified label on strict and single-window degraded chains`() {
        val strictDec = assessEnter("com.xingin.xhs", ".SearchActivity", SafetyTarget(focusIdentity = strict, focusedInputBounds = "[10,20][100,80]", inputCommitEvidence = commit("常规生产回车测试", strict)))
        val strictCard = (strictDec as SafetyDecision.ConfirmationRequired).cardText("c-1")
        assertTrue(strictCard.contains("目标会话：未绑定会话标题，请核对屏幕") && strictCard.contains("实际输入预览：常规生产回车测试"))

        val degDec = assessEnter("com.tencent.mm", ".ui.LauncherUI", SafetyTarget(focusIdentity = degraded, focusedInputBounds = null, inputCommitEvidence = commit("常规降级回车测试", degraded)))
        val degCard = (degDec as SafetyDecision.ConfirmationRequired).cardText("c-2")
        assertTrue(degCard.contains("目标会话：未绑定会话标题，请核对屏幕") && degCard.contains("已降级为 IME 单命名空间"))
    }

    @Test
    fun `release enter without input commit or with mismatched prepared target fails closed`() {
        val noInput = assessEnter("com.tencent.mm", ".ui.LauncherUI", SafetyTarget(focusIdentity = strict, focusedInputBounds = "[10,20][100,80]"))
        assertEquals(ErrorCode.E_BLOCKED, (noInput as SafetyDecision.Blocked).code)

        val mismatched = assessEnter(
            "com.tencent.mm", ".ui.LauncherUI",
            SafetyTarget(
                focusIdentity = strict, focusedInputBounds = "[10,20][100,80]",
                inputCommitEvidence = commit("P0 安全硬门测试", strict),
                preparedTargetEvidence = PreparedTargetEvidence(9, "文件传输助手", "com.other.app", strict, "[10,20][100,80]", 1_000, 61_000),
            ),
        )
        assertEquals(ErrorCode.E_BLOCKED, (mismatched as SafetyDecision.Blocked).code)
    }
}
