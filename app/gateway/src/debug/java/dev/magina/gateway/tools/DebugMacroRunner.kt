package dev.magina.gateway.tools

import android.graphics.Rect
import android.os.SystemClock
import dev.magina.gateway.Gateway
import dev.magina.gateway.a11y.AtomicWindowState
import dev.magina.gateway.a11y.FocusedInputIdentity
import dev.magina.gateway.a11y.GatewayA11yService
import dev.magina.gateway.a11y.IntRect
import dev.magina.gateway.a11y.MIN_RECOGNITION_OCR_CONFIDENCE
import dev.magina.gateway.a11y.P0ElementStage
import dev.magina.gateway.a11y.P0FixedQueryValidator
import dev.magina.gateway.a11y.P0FocusProbe
import dev.magina.gateway.a11y.P0FocusProbeValidator
import dev.magina.gateway.a11y.P0MacroElement
import dev.magina.gateway.a11y.P0MacroFocus
import dev.magina.gateway.a11y.P0MacroForeground
import dev.magina.gateway.a11y.P0MacroSnapshot
import dev.magina.gateway.a11y.P0PreparedTargetFinalState
import dev.magina.gateway.a11y.P0PreparedTargetRecorderValidator
import dev.magina.gateway.a11y.P0RefStage
import dev.magina.gateway.a11y.P0StageRefAction
import dev.magina.gateway.a11y.P0StageRefActionValidator
import dev.magina.gateway.a11y.P0WeChatPrepareAdapter
import dev.magina.gateway.a11y.P0WeChatPrepareConfig
import dev.magina.gateway.a11y.P0WeChatPrepareMacro
import dev.magina.gateway.a11y.P0_FIXED_FILE_TRANSFER_QUERY
import dev.magina.gateway.a11y.P0_PREPARE_MACRO_NAME
import dev.magina.gateway.a11y.P0_WECHAT_PACKAGE
import dev.magina.gateway.a11y.p0FocusProbeRegion
import dev.magina.gateway.a11y.validInScreen
import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.ime.ImeBridge
import org.json.JSONArray
import org.json.JSONObject

// ---------- Debug P0 原子闸门与 GatewayA11yService 扩展（从 src/main 迁入，提升 release 隔离） ----------

internal data class FreshClickExpectation(
    val revision: Long, val expectedWindowId: Int, val expectedPackage: String, val imeMustBeHidden: Boolean,
)

internal data class FreshValidatedRef(
    val ref: String, val captureRevision: Long, val visionGeneration: Long, val foregroundWindowId: Int,
)

internal data class FreshPreparedInputProof(
    val captureRevision: Long, val foregroundWindowId: Int,
    val nodePresent: Boolean, val nodeId: String?, val imeSessionId: String?,
    val focused: Boolean, val editable: Boolean, val bounds: IntRect?,
)

internal fun requireFreshWindowState(expected: FreshClickExpectation, current: AtomicWindowState) {
    if (current.revision != expected.revision || current.windowId != expected.expectedWindowId ||
        !current.foregroundKnown || current.packageName != expected.expectedPackage ||
        current.blockingOverlay || (expected.imeMustBeHidden && current.imeVisible)
    ) throw GatewayError(ErrorCode.E_STALE_REF, "点击前页面、前台窗口、遮挡或 IME 状态已变化", channel = "a11y", retryable = true)
}

internal fun isFreshSearchFocusValid(
    nodePresent: Boolean, focused: Boolean, editable: Boolean, screenWidth: Int, screenHeight: Int, bounds: IntRect,
): Boolean = nodePresent && focused && editable && bounds.validInScreen(screenWidth, screenHeight) &&
    bounds.centerY <= screenHeight * 0.30

private fun GatewayA11yService.performFreshVisionClick(
    expectedPackage: String, imeMustBeHidden: Boolean, selectValidatedRef: (JSONObject) -> FreshValidatedRef,
): Boolean = synchronized(this) {
    rejectWhileConfirming()
    val fresh = forceFreshVision("interactive", maxElements = 400)
    val proof = selectValidatedRef(fresh)
    val captureRev = fresh.getLong("capture_revision")
    val visionGen = fresh.optLong("vision_generation", 0)
    val fgWinId = fresh.getInt("foreground_window_id")
    if (proof.captureRevision != captureRev || proof.visionGeneration != visionGen ||
        proof.foregroundWindowId != fgWinId || captureRev != fresh.getLong("revision") || visionGen <= 0
    ) throw GatewayError(ErrorCode.E_STALE_REF, "点击 proof 未绑定同一 capture revision 与 vision generation", channel = "vision", retryable = true)
    val target = resolve(proof.ref)
    requireFreshWindowState(FreshClickExpectation(captureRev, fgWinId, expectedPackage, imeMustBeHidden), readAtomicWindowState())
    perform(target, "click", JSONObject())
    true
}

private fun <T> GatewayA11yService.withFreshPreparedTargetGuard(
    expectedPackage: String, validateAndRecord: (JSONObject, FreshPreparedInputProof) -> T,
): T = synchronized(this) {
    rejectWhileConfirming()
    val fresh = forceFreshVision("interactive", maxElements = 400)
    val captureRev = fresh.getLong("capture_revision")
    val winId = fresh.getInt("foreground_window_id")
    val problems = buildList {
        if (captureRev != fresh.getLong("revision")) add("capture_revision 与 revision 不一致")
        if (fresh.optLong("vision_generation", 0) <= 0) add("vision_generation 无效")
        if (winId < 0) add("前台窗口 id 无效")
        if (fresh.optBoolean("blocking_overlay", true)) add("存在遮挡浮层")
        val s = ImeBridge.session()
        if (s == null) add("没有活的 IME 输入会话")
        else if (!s.belongsTo(expectedPackage)) add("IME 输入会话不属于目标 App（session=${s.packageName ?: "未知"}）")
    }
    if (problems.isNotEmpty()) throw GatewayError(
        ErrorCode.E_STALE_REF, "准备目标的 fresh proof 无效：${problems.joinToString("、")}", channel = "vision", retryable = false,
    )
    fun requireCurrent() {
        requireFreshWindowState(FreshClickExpectation(captureRev, winId, expectedPackage, false), readAtomicWindowState())
        if (ImeBridge.session()?.belongsTo(expectedPackage) != true) throw GatewayError(
            ErrorCode.E_STALE_REF, "准备目标终验时 IME 输入会话已失效或不属于目标 App", channel = "vision", retryable = false,
        )
    }
    fun readInputProof(): FreshPreparedInputProof {
        val node = focusedEditable()
        val present = node?.let { runCatching { it.refresh() }.getOrDefault(false) } == true
        val usable = present && node?.isEditable == true
        val bounds = node?.takeIf { usable }?.let { Rect().also(it::getBoundsInScreen) }?.let { IntRect(it.left, it.top, it.right, it.bottom) }
        return FreshPreparedInputProof(
            captureRev, winId, present, node?.takeIf { usable }?.let(FocusedInputIdentity::fromRefreshedNode),
            ImeBridge.focusedInputId, present && node?.isFocused == true, present && node?.isEditable == true, bounds,
        )
    }
    requireCurrent()
    val inputProof = readInputProof()
    val result = validateAndRecord(fresh, inputProof)
    requireCurrent()
    if (readInputProof() != inputProof) throw GatewayError(
        ErrorCode.E_STALE_REF, "准备目标记录期间 focused input proof 已变化", channel = "vision", retryable = false,
    )
    result
}

private fun GatewayA11yService.isFreshSearchCommitStateCurrent(expectedRevision: Long, expectedWindowId: Int, expectedPackage: String): Boolean {
    val exp = FreshClickExpectation(expectedRevision, expectedWindowId, expectedPackage, false)
    if (runCatching { requireFreshWindowState(exp, readAtomicWindowState()) }.isFailure) return false
    val m = resources.displayMetrics
    val node = focusedEditable()
    val refreshed = node?.let { runCatching { it.refresh() }.getOrDefault(false) } == true
    val b = node?.let { Rect().also(it::getBoundsInScreen) }?.let { IntRect(it.left, it.top, it.right, it.bottom) } ?: IntRect(0, 0, 0, 0)
    return isFreshSearchFocusValid(refreshed, refreshed && node?.isFocused == true, refreshed && node?.isEditable == true, m.widthPixels, m.heightPixels, b) &&
        runCatching { requireFreshWindowState(exp, readAtomicWindowState()) }.isSuccess
}

private fun GatewayA11yService.performValidatedFocusProbe(probe: P0FocusProbe): Boolean {
    rejectWhileConfirming()
    if (probe.captureRevision != probe.snapshotRevision) throw GatewayError(
        ErrorCode.E_STALE_REF, "输入框聚焦 proof 未绑定 capture revision", channel = "a11y", retryable = false,
    )
    val exp = FreshClickExpectation(probe.captureRevision, probe.proof.foregroundWindowId, P0_WECHAT_PACKAGE, imeMustBeHidden = true)
    requireFreshWindowState(exp, readAtomicWindowState())
    val m = resources.displayMetrics
    val box = p0FocusProbeRegion(probe.screenWidth, probe.screenHeight, systemBottomInset())
    val expectedRegion = IntRect(box[0], box[1], box[2], box[3])
    val geomOk = probe.screenWidth == m.widthPixels && probe.screenHeight == m.heightPixels &&
        probe.region == expectedRegion && probe.x == expectedRegion.centerX && probe.y == expectedRegion.centerY
    val tb = probe.proof.titleBounds
    val titleOk = tb.validInScreen(probe.screenWidth, probe.screenHeight) &&
        tb.centerY in (probe.screenHeight * 0.02).toInt()..(probe.screenHeight * 0.12).toInt() &&
        tb.centerX in (probe.screenWidth * 0.30).toInt()..(probe.screenWidth * 0.70).toInt()
    val proofOk = probe.proof.titleConfidence.isFinite() && probe.proof.titleConfidence >= MIN_RECOGNITION_OCR_CONFIDENCE &&
        probe.proof.visionGeneration > 0 && probe.proof.title == P0_FIXED_FILE_TRANSFER_QUERY &&
        probe.proof.titleSource in setOf("ocr", "fused") && probe.proof.sensitiveSurfaceAbsent &&
        probe.proof.blockingOverlayAbsent && titleOk && !hasBlockingOverlayNow()
    if (!geomOk || !proofOk || revision != probe.snapshotRevision) throw GatewayError(
        if (revision != probe.snapshotRevision) ErrorCode.E_STALE_REF else ErrorCode.E_BLOCKED,
        if (revision != probe.snapshotRevision) "输入框聚焦探针的快照 revision 已过期" else "输入框聚焦探针的屏幕或候选区校验失败",
        channel = "a11y", retryable = false,
    )
    if (focusedEditable()?.let { it.refresh() } == true) return true
    return tapGesture(probe.x.toFloat(), probe.y.toFloat()) { requireFreshWindowState(exp, readAtomicWindowState()) }
}

// ---------- Debug Macro Runner ----------

internal object MacroRunnerFactory {
    private const val PROBE_STATE_ATTEMPTS = 3

    fun probeRegionState(args: JSONObject): JSONObject {
        if (args.keys().asSequence().any()) throw GatewayError(
            ErrorCode.E_INVALID_ARG, "p0_probe_region_state 不接受任何参数", channel = "macro", retryable = false,
        )
        val sensitiveWords = Gateway.skills.dangerWords + Gateway.skills.sensitiveTargets
        val adapter = AndroidP0WeChatPrepareAdapter(GatewayA11yService.require(), sensitiveWords)
        var snapshot = adapter.forceFreshVision()
        var ready = P0FocusProbeValidator.build(snapshot, sensitiveWords) != null
        var attempt = 0
        while (!ready && ++attempt < PROBE_STATE_ATTEMPTS) {
            snapshot = adapter.forceFreshVision()
            ready = P0FocusProbeValidator.build(snapshot, sensitiveWords) != null
        }
        val texts = P0FocusProbeValidator.probeRegionTexts(snapshot)
        val sendControl = P0FocusProbeValidator.visibleSendControl(snapshot)
        val box = p0FocusProbeRegion(snapshot.screenWidth, snapshot.screenHeight, snapshot.systemBottomInset)
        return JSONObject()
            .put("empty", texts.isEmpty() && !sendControl).put("probe_ready", ready)
            .put("reason", if (ready) "" else P0FocusProbeValidator.rejectionReason(snapshot, sensitiveWords))
            .put("visible_send_control", sendControl).put("region", JSONArray(box.toList()))
            .put("system_bottom_inset", snapshot.systemBottomInset)
            .put("texts", JSONArray(texts.map {
                JSONObject().put("text", it.text.take(24)).put("desc", it.description.take(24)).put("source", it.source)
                    .put("bounds", JSONArray(listOf(it.bounds.left, it.bounds.top, it.bounds.right, it.bounds.bottom)))
            }))
    }

    fun run(args: JSONObject): JSONObject {
        Gateway.preparedTargetEvidence.clear()
        val keys = args.keys().asSequence().toSet()
        val name = args.opt("name")
        if (keys != setOf("name") || name !is String) throw GatewayError(
            ErrorCode.E_INVALID_ARG, "macro_run 只接受唯一白名单 name，禁止额外文本、联系人或坐标参数", channel = "macro", retryable = false,
        )
        if (name != P0_PREPARE_MACRO_NAME) throw GatewayError(
            ErrorCode.E_INVALID_ARG, "debug 宏不在验收白名单", channel = "macro", retryable = false,
        )
        val sensitiveWords = Gateway.skills.dangerWords + Gateway.skills.sensitiveTargets
        val service = GatewayA11yService.require()
        val adapter = AndroidP0WeChatPrepareAdapter(service, sensitiveWords)
        val result = P0WeChatPrepareMacro(adapter, P0WeChatPrepareConfig(sensitiveSurfaceWords = sensitiveWords)).run()
        val output = result.toJson()
        return try {
            service.withFreshPreparedTargetGuard(P0_WECHAT_PACKAGE) { rawFresh, proof ->
                val fresh = adapter.decodeForRecorder(rawFresh)
                val fgJson = service.ctx(Gateway.caps())
                val focused = UiTools.focusedInputSnapshot(service, allowCursorAnchor = false)
                val finalState = P0PreparedTargetFinalState(
                    foreground = P0MacroForeground(fgJson.optBoolean("foreground_known", false), fgJson.optString("app")),
                    snapshot = fresh,
                    focused = P0MacroFocus(
                        proof.nodePresent, ImeBridge.active, ImeBridge.hasInputConnection(), ImeBridge.focusedInputId,
                        proof.focused, proof.editable,
                        stage = proof.bounds?.let { b ->
                            if (b.centerY >= service.resources.displayMetrics.heightPixels * 0.75) P0ElementStage.BOTTOM_INPUT else P0ElementStage.CONTENT
                        },
                        sessionPackage = ImeBridge.sessionPackage,
                    ),
                    focusedBounds = proof.bounds,
                    uiFocusedInputId = focused.a11yId,
                    uiFocusedBounds = focused.bounds?.let { IntRect(it.left, it.top, it.right, it.bottom) },
                    imeFocusedInputId = ImeBridge.focusedInputId,
                    imeSessionPackage = ImeBridge.sessionPackage,
                    inputProofRevision = proof.captureRevision,
                    inputProofWindowId = proof.foregroundWindowId,
                    inputProofNodeId = proof.nodeId,
                    inputProofImeSessionId = proof.imeSessionId,
                    inputProofBounds = proof.bounds,
                )
                val validated = P0PreparedTargetRecorderValidator.validateAndRecord(result, finalState, sensitiveWords) { t ->
                    Gateway.preparedTargetEvidence.record(
                        t.label, t.packageName, t.identity,
                        t.bounds?.let { "[${it.left},${it.top}][${it.right},${it.bottom}]" },
                    )
                }
                output.put("identity_source", validated.identity.source.name.lowercase())
                    .put("focused_input_id", validated.identity.a11yInputId ?: JSONObject.NULL)
                    .put("ime_session_id", validated.identity.imeSessionId)
                    .put("focused_input_bounds", validated.bounds?.let { JSONArray(listOf(it.left, it.top, it.right, it.bottom)) } ?: JSONObject.NULL)
            }
        } catch (error: Throwable) {
            Gateway.preparedTargetEvidence.clear()
            throw error
        }
    }
}

private class AndroidP0WeChatPrepareAdapter(
    private val service: GatewayA11yService,
    private val sensitiveSurfaceWords: List<String>,
) : P0WeChatPrepareAdapter {
    override fun foreground(): P0MacroForeground = service.ctx(Gateway.caps()).let {
        P0MacroForeground(it.optBoolean("foreground_known", false), it.optString("app"))
    }

    override fun snapshot(): P0MacroSnapshot = decodeSnapshot(service.snapshot("interactive", maxElements = 400))
    override fun forceFreshVision(): P0MacroSnapshot = decodeSnapshot(service.forceFreshVision("interactive", maxElements = 400))
    fun decodeForRecorder(raw: JSONObject): P0MacroSnapshot = decodeSnapshot(raw)

    private fun decodeSnapshot(raw: JSONObject): P0MacroSnapshot {
        val m = service.resources.displayMetrics
        val rev = raw.getLong("revision")
        val capRev = raw.optLong("capture_revision", Long.MIN_VALUE)
        if (capRev != rev) throw GatewayError(ErrorCode.E_STALE_REF, "fresh snapshot 未绑定同一 capture revision", channel = "p0-wechat-prepare", retryable = true)
        val arr = raw.getJSONArray("elements")
        val elements = buildList {
            for (i in 0 until arr.length()) {
                val it = arr.getJSONObject(i)
                val b = it.optJSONArray("bounds") ?: continue
                if (b.length() != 4) continue
                val rect = IntRect(b.getInt(0), b.getInt(1), b.getInt(2), b.getInt(3))
                val role = it.optString("role")
                val text = it.optString("text")
                val desc = it.optString("desc")
                val norm = (text + desc).replace(Regex("[\\s：:]+"), "")
                val stage = when {
                    (role == "input" && rect.centerY <= m.heightPixels * 0.30) || norm == "搜索" || norm == "取消" -> P0ElementStage.SEARCH
                    rect.centerY in (m.heightPixels * 0.02).toInt()..(m.heightPixels * 0.12).toInt() -> P0ElementStage.TOOLBAR
                    rect.centerY >= m.heightPixels * 0.75 -> P0ElementStage.BOTTOM_INPUT
                    else -> P0ElementStage.CONTENT
                }
                add(P0MacroElement(
                    it.optString("ref"), role, text, desc, rect, it.optString("source"),
                    it.takeIf { o -> o.has("confidence") }?.optDouble("confidence")?.takeIf(Double::isFinite), stage,
                ))
            }
        }
        return P0MacroSnapshot(
            m.widthPixels, m.heightPixels, elements, rev, capRev, raw.optInt("foreground_window_id", -1),
            raw.optLong("vision_generation", 0), raw.optBoolean("blocking_overlay", true),
            raw.optBoolean("ime_visible", false), raw.optInt("system_bottom_inset", 0),
        )
    }

    override fun enterFixedFileTransferQuery(): Boolean {
        val fresh = forceFreshVision()
        val focus = focusedInput()
        P0FixedQueryValidator.requireAllowed(fresh, foreground(), focus, sensitiveSurfaceWords)
        val expectedId = focus.fingerprint ?: return false
        Gateway.inputCommitEvidence.clear()
        return try {
            ImeBridge.commitIfCurrentSession(expectedId, P0_FIXED_FILE_TRANSFER_QUERY) {
                ImeBridge.focusedInputId == expectedId && fresh.visionGeneration > 0 &&
                    service.isFreshSearchCommitStateCurrent(fresh.captureRevision, fresh.foregroundWindowId, P0_WECHAT_PACKAGE)
            }
        } finally {
            Gateway.inputCommitEvidence.clear()
        }
    }

    override fun clickStage(action: P0StageRefAction): Boolean = runCatching {
        service.performFreshVisionClick(P0_WECHAT_PACKAGE, action.stage in setOf(P0RefStage.SEARCH_ENTRY, P0RefStage.INPUT_FIELD)) { raw ->
            val snap = decodeSnapshot(raw)
            val actual = P0StageRefActionValidator.revalidate(action, snap, foreground(), sensitiveSurfaceWords)
            FreshValidatedRef(actual.ref, snap.captureRevision, snap.visionGeneration, snap.foregroundWindowId)
        }
    }.getOrElse { if (it is GatewayError) throw it else false }

    override fun probeFocus(probe: P0FocusProbe): Boolean {
        val proof = P0FocusProbeValidator.revalidateForAction(probe, forceFreshVision(), foreground(), sensitiveSurfaceWords)
        return service.performValidatedFocusProbe(proof)
    }

    override fun focusedInput(): P0MacroFocus {
        val node = service.focusedEditable()?.takeIf { it.refresh() }
        val h = service.resources.displayMetrics.heightPixels
        val b = node?.let { Rect().also(it::getBoundsInScreen) }
        val summary = node?.let { "cls=${it.className} pkg=${it.packageName} id=${it.viewIdResourceName} bounds=$b" }
        val stage = b?.let {
            when { it.centerY() <= h * 0.30 -> P0ElementStage.SEARCH; it.centerY() >= h * 0.75 -> P0ElementStage.BOTTOM_INPUT; else -> P0ElementStage.CONTENT }
        }
        return P0MacroFocus(
            node != null, ImeBridge.active, ImeBridge.hasInputConnection(), ImeBridge.focusedInputId,
            node?.isFocused == true, node?.isEditable == true, stage, ImeBridge.sessionPackage, summary,
        )
    }

    override fun monotonicMs(): Long = SystemClock.elapsedRealtime()
    override fun sleep(ms: Long) = Thread.sleep(ms)
}
