package dev.magina.gateway.tools

import dev.magina.gateway.a11y.AtomicWindowState
import dev.magina.gateway.a11y.IntRect
import dev.magina.gateway.a11y.P0ElementStage
import dev.magina.gateway.a11y.P0MacroElement
import dev.magina.gateway.a11y.P0MacroFocus
import dev.magina.gateway.a11y.P0MacroForeground
import dev.magina.gateway.a11y.P0MacroSnapshot
import dev.magina.gateway.a11y.P0PreparedTargetFinalState
import dev.magina.gateway.a11y.P0PreparedTargetRecorderValidator
import dev.magina.gateway.a11y.P0WeChatPrepareResult
import dev.magina.gateway.a11y.P0_FILE_TRANSFER_ASSISTANT
import dev.magina.gateway.a11y.P0_PREPARE_MACRO_NAME
import dev.magina.gateway.a11y.P0_PROBE_BOTTOM_MARGIN_PX
import dev.magina.gateway.a11y.P0_PROBE_HEIGHT_PX
import dev.magina.gateway.a11y.P0_WECHAT_PACKAGE
import dev.magina.gateway.a11y.p0FocusProbeRegion
import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.core.IdentitySource
import dev.magina.gateway.core.Level
import dev.magina.gateway.mcp.ToolRegistry
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** debug 宏目录、分发器边界、终验记录器、盲点安全区与原子窗口闸门单测。 */
class DebugMacroAndRecorderTest {
    private val nodeId = "7|com.tencent.mm:id/chat_input|android.widget.EditText|com.tencent.mm|100,1600,980,1760"
    private val imeId = "ime|0123456789abcdef01234567"
    private val bounds = IntRect(100, 1_600, 980, 1_760)
    private val result = P0WeChatPrepareResult(true, P0_WECHAT_PACKAGE, P0_FILE_TRANSFER_ASSISTANT, imeId, 2, false)
    private val snap = P0MacroSnapshot(
        1_080, 1_920,
        listOf(P0MacroElement("title", "text", P0_FILE_TRANSFER_ASSISTANT, "", IntRect(350, 60, 730, 150), "ocr", 0.99, P0ElementStage.TOOLBAR)),
        revision = 20, captureRevision = 20, foregroundWindowId = 7, visionGeneration = 9, blockingOverlay = false, imeVisible = true,
    )
    private val strictState = P0PreparedTargetFinalState(
        P0MacroForeground(true, P0_WECHAT_PACKAGE), snap,
        P0MacroFocus(true, true, true, imeId, focused = true, editable = true, stage = P0ElementStage.BOTTOM_INPUT),
        bounds, nodeId, bounds, imeId, P0_WECHAT_PACKAGE, 20, 7, nodeId, imeId, bounds,
    )
    private val imeOnlyState = strictState.copy(
        focused = P0MacroFocus(false, true, true, imeId, focused = false, editable = false, stage = null, sessionPackage = P0_WECHAT_PACKAGE),
        focusedBounds = null, uiFocusedInputId = null, uiFocusedBounds = null, inputProofNodeId = null, inputProofBounds = null,
    )

    @Test
    fun `debug catalog and MacroRunnerFactory enforce closed schemas, whitelists, and stub removal`() {
        val macroSchema = ToolRegistry.tools.single { it.name == "macro_run" }.inputSchema
        assertFalse(macroSchema.getBoolean("additionalProperties"))
        assertEquals(setOf("name"), macroSchema.getJSONObject("properties").keys().asSequence().toSet())
        assertEquals(P0_PREPARE_MACRO_NAME, macroSchema.getJSONObject("properties").getJSONObject("name").getJSONArray("enum").getString(0))

        val probeTool = requireNotNull(ToolRegistry.tools.firstOrNull { it.name == "p0_probe_region_state" })
        assertEquals(Level.R, probeTool.level)
        assertEquals(0, probeTool.inputSchema.getJSONObject("properties").length())
        assertFalse(probeTool.inputSchema.getBoolean("additionalProperties"))

        listOf("app_stop", "notification_reply", "ui_diff", "ime_editor_info").forEach { removed ->
            assertFalse("不应暴露 $removed", ToolRegistry.tools.any { it.name == removed })
        }

        val notif = requireNotNull(ToolRegistry.tools.firstOrNull { it.name == "notifications_list" })
        assertEquals(Level.R, notif.level)
        assertEquals("notif", ToolRegistry.channelOf("notifications_list"))
        assertFalse("notifications_list" in ToolRegistry.BLOCKED_APP_ALLOWED)
        val listed = (0 until ToolRegistry.listToolsJson().length()).map { ToolRegistry.listToolsJson().getJSONObject(it).getString("name") }
        assertTrue("notifications_list" in listed)

        listOf(
            JSONObject(),
            JSONObject().put("name", "anything_else"),
            JSONObject().put("name", P0_PREPARE_MACRO_NAME).put("text", "x"),
            JSONObject().put("name", P0_PREPARE_MACRO_NAME).put("contact", "someone"),
            JSONObject().put("name", P0_PREPARE_MACRO_NAME).put("x", 500),
        ).forEach { bad ->
            assertEquals(ErrorCode.E_INVALID_ARG, assertThrows(GatewayError::class.java) { MacroRunnerFactory.run(bad) }.code)
        }
    }

    @Test
    fun `P0PreparedTargetRecorderValidator accepts valid strict and degraded states and rejects all drift or partial evidence`() {
        var recs = 0
        val vStrict = P0PreparedTargetRecorderValidator.validateAndRecord(result, strictState, emptyList()) { recs++ }
        assertEquals(1, recs); assertEquals(IdentitySource.A11Y, vStrict.identity.source); assertEquals(bounds, vStrict.bounds)

        val vDeg = P0PreparedTargetRecorderValidator.validateAndRecord(result.copy(imeOnlyIdentity = true), imeOnlyState, emptyList()) { recs++ }
        assertEquals(2, recs); assertEquals(IdentitySource.IME_ONLY, vDeg.identity.source); assertNull(vDeg.bounds)

        // 残留非输入节点同样允许降级
        val vRes = P0PreparedTargetRecorderValidator.validateAndRecord(
            result.copy(imeOnlyIdentity = true), imeOnlyState.copy(focused = imeOnlyState.focused.copy(nodePresent = true)), emptyList(),
        ) { recs++ }
        assertEquals(3, recs); assertEquals(IdentitySource.IME_ONLY, vRes.identity.source)

        // 部分 a11y 残留或声称降级错配均拒
        listOf(
            true to imeOnlyState.copy(inputProofNodeId = nodeId),
            true to imeOnlyState.copy(uiFocusedBounds = bounds),
            true to imeOnlyState.copy(focusedBounds = bounds),
            true to imeOnlyState.copy(inputProofBounds = bounds),
            true to imeOnlyState.copy(focused = imeOnlyState.focused.copy(nodePresent = true, focused = true)),
            true to imeOnlyState.copy(focused = imeOnlyState.focused.copy(nodePresent = true, editable = true)),
            false to imeOnlyState,
            true to strictState,
        ).forEach { (claimDeg, st) ->
            var r = 0
            assertEquals(ErrorCode.E_STALE_REF, assertThrows(GatewayError::class.java) {
                P0PreparedTargetRecorderValidator.validateAndRecord(result.copy(imeOnlyIdentity = claimDeg), st, emptyList()) { r++ }
            }.code)
            assertEquals(0, r)
        }

        // 标题/置信度/nodeId/imeSession/revision/window/bounds/overlay/敏感面漂移一律 E_STALE_REF
        val sensSnap = snap.copy(elements = snap.elements + P0MacroElement("d", "text", "确认支付", "", IntRect(10, 500, 400, 580), "a11y", stage = P0ElementStage.CONTENT))
        listOf(
            strictState.copy(snapshot = snap.copy(elements = snap.elements.map { it.copy(text = "其他会话") })),
            strictState.copy(snapshot = snap.copy(elements = snap.elements.map { it.copy(confidence = 0.40) })),
            strictState.copy(uiFocusedInputId = nodeId.replace("|100,", "|101,")),
            strictState.copy(inputProofNodeId = nodeId.replace("|100,", "|101,")),
            strictState.copy(imeFocusedInputId = "ime|fedcba9876543210fedcba98"),
            strictState.copy(inputProofImeSessionId = "ime|fedcba9876543210fedcba98"),
            strictState.copy(snapshot = snap.copy(captureRevision = 19)),
            strictState.copy(inputProofRevision = 19),
            strictState.copy(inputProofWindowId = 8),
            strictState.copy(focused = strictState.focused.copy(focused = false)),
            strictState.copy(focusedBounds = IntRect(-1, 1_600, 980, 1_760)),
            strictState.copy(snapshot = snap.copy(blockingOverlay = true)),
            strictState.copy(snapshot = sensSnap),
        ).forEach { bad ->
            var r = 0
            assertEquals(ErrorCode.E_STALE_REF, assertThrows(GatewayError::class.java) {
                P0PreparedTargetRecorderValidator.validateAndRecord(result, bad, listOf("支付")) { r++ }
            }.code)
            assertEquals(0, r)
        }
    }

    @Test
    fun `p0FocusProbeRegion, requireFreshWindowState, and isFreshSearchFocusValid hold geometry and atomicity invariants`() {
        val box = p0FocusProbeRegion(1260, 2800, 63)
        assertTrue(box[1] >= 2634 && box[3] <= 2755)
        assertEquals(302, box[0]); assertEquals(957, box[2])
        assertEquals(2800 - 63 - P0_PROBE_BOTTOM_MARGIN_PX, box[3])
        listOf(1920, 2340, 2800, 3200).forEach { h ->
            val b = p0FocusProbeRegion(1080, h, 48)
            assertEquals(P0_PROBE_HEIGHT_PX, b[3] - b[1])
        }
        assertEquals(120, p0FocusProbeRegion(1260, 2800, 0)[3] - p0FocusProbeRegion(1260, 2800, 120)[3])

        val exp = FreshClickExpectation(7, 42, P0_WECHAT_PACKAGE, imeMustBeHidden = true)
        val ok = AtomicWindowState(7, true, 42, P0_WECHAT_PACKAGE, false, false)
        requireFreshWindowState(exp, ok)
        listOf(
            ok.copy(revision = 8), ok.copy(windowId = 43), ok.copy(packageName = "com.android.launcher"),
            ok.copy(foregroundKnown = false), ok.copy(blockingOverlay = true), ok.copy(imeVisible = true),
        ).forEach { bad ->
            assertEquals(ErrorCode.E_STALE_REF, assertThrows(GatewayError::class.java) { requireFreshWindowState(exp, bad) }.code)
        }

        assertTrue(isFreshSearchFocusValid(true, true, true, 1080, 2400, IntRect(40, 80, 1040, 220)))
        assertFalse(isFreshSearchFocusValid(true, false, true, 1080, 2400, IntRect(40, 80, 1040, 220)))
        assertFalse(isFreshSearchFocusValid(true, true, false, 1080, 2400, IntRect(40, 80, 1040, 220)))
        assertFalse(isFreshSearchFocusValid(true, true, true, 1080, 2400, IntRect(40, 1800, 1040, 1950)))
    }
}
