package dev.magina.gateway.a11y

// debug-only P0 验收状态机与终验器；release 源集不可见。

import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.FocusIdentity
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.core.IdentitySource
import dev.magina.gateway.core.SafetyPolicy
import org.json.JSONObject

internal const val P0_WECHAT_PACKAGE = "com.tencent.mm"
internal const val P0_FILE_TRANSFER_ASSISTANT = "文件传输助手"
internal const val P0_PREPARE_MACRO_NAME = "p0_wechat_file_transfer_prepare"
internal const val P0_FIXED_FILE_TRANSFER_QUERY = "文件传输助手"
internal const val P0_PROBE_BOTTOM_MARGIN_PX = 10
internal const val P0_PROBE_HEIGHT_PX = 90

/** 空白输入框盲点安全区（锚定系统底部 inset，避开语音与右侧按钮）。 */
internal fun p0FocusProbeRegion(width: Int, height: Int, bottomInset: Int): IntArray {
    val bottom = height - bottomInset - P0_PROBE_BOTTOM_MARGIN_PX
    return intArrayOf((width * 0.24).toInt(), bottom - P0_PROBE_HEIGHT_PX, (width * 0.76).toInt(), bottom)
}

internal fun p0Normalize(value: String): String = value.replace(Regex("[\\s：:·•]+"), "").trim()

internal fun IntRect.validInScreen(w: Int, h: Int): Boolean =
    w > 0 && h > 0 && left >= 0 && top >= 0 && right <= w && bottom <= h && width > 0 && height > 0

internal fun IntRect.intersects(other: IntRect): Boolean =
    left < other.right && right > other.left && top < other.bottom && bottom > other.top

internal data class P0MacroForeground(val known: Boolean, val packageName: String)
internal enum class P0ElementStage { TOOLBAR, SEARCH, CONTENT, BOTTOM_INPUT }

internal data class P0MacroElement(
    val ref: String, val role: String, val text: String, val description: String,
    val bounds: IntRect, val source: String = "a11y", val confidence: Double? = null,
    val stage: P0ElementStage = P0ElementStage.CONTENT,
) {
    fun trustedAction(w: Int, h: Int): Boolean = bounds.validInScreen(w, h) && when (source) {
        "a11y" -> true
        "ocr", "fused" -> confidence != null && confidence.isFinite() && confidence >= MIN_ACTION_OCR_CONFIDENCE
        else -> false
    }

    fun trustedRecognition(w: Int, h: Int): Boolean =
        ConversationTitlePolicy.isTrustedForRecognition(source, confidence) && bounds.validInScreen(w, h)
}

internal data class P0MacroSnapshot(
    val screenWidth: Int, val screenHeight: Int, val elements: List<P0MacroElement>,
    val revision: Long = 0, val captureRevision: Long = revision, val foregroundWindowId: Int = 1,
    val visionGeneration: Long = 0, val blockingOverlay: Boolean = false,
    val imeVisible: Boolean = false, val systemBottomInset: Int = 0,
)

internal data class P0MacroFocus(
    val nodePresent: Boolean, val imeActive: Boolean, val inputConnectionAvailable: Boolean,
    val fingerprint: String?, val focused: Boolean = nodePresent, val editable: Boolean = false,
    val stage: P0ElementStage? = null, val sessionPackage: String? = null, val nodeSummary: String? = null,
) {
    val imeReady: Boolean get() = imeActive && inputConnectionAvailable && !fingerprint.isNullOrBlank()
    val a11yNodeReady: Boolean get() = nodePresent && editable && focused && stage != null
    val a11yAbsent: Boolean get() = !nodePresent || (!editable && !focused)
    fun strictReadyAt(expected: P0ElementStage): Boolean = imeReady && a11yNodeReady && stage == expected
    fun degradedReadyAt(expectedPackage: String): Boolean = imeReady && sessionPackage == expectedPackage && a11yAbsent
    fun readyAt(expected: P0ElementStage, expectedPackage: String): Boolean =
        strictReadyAt(expected) || degradedReadyAt(expectedPackage)
    fun degradedAt(expected: P0ElementStage, expectedPackage: String): Boolean =
        readyAt(expected, expectedPackage) && !strictReadyAt(expected)
}

internal data class P0FocusProof(
    val title: String, val titleSource: String, val titleConfidence: Double, val titleBounds: IntRect,
    val captureRevision: Long, val visionGeneration: Long, val foregroundWindowId: Int,
    val sensitiveSurfaceAbsent: Boolean, val blockingOverlayAbsent: Boolean,
)

internal data class P0FocusProbe(
    val screenWidth: Int, val screenHeight: Int, val region: IntRect, val x: Int, val y: Int,
    val snapshotRevision: Long, val captureRevision: Long, val foregroundWindowId: Int, val proof: P0FocusProof,
)

internal enum class P0RefStage { SEARCH_ENTRY, TARGET_CONVERSATION, INPUT_FIELD }

internal data class P0StageRefAction(
    val stage: P0RefStage, val expectedText: String, val screenWidth: Int, val screenHeight: Int,
    val snapshotRevision: Long, val visionGeneration: Long,
)

internal interface P0WeChatPrepareAdapter {
    fun foreground(): P0MacroForeground
    fun snapshot(): P0MacroSnapshot
    fun forceFreshVision(): P0MacroSnapshot
    fun enterFixedFileTransferQuery(): Boolean
    fun clickStage(action: P0StageRefAction): Boolean
    fun probeFocus(probe: P0FocusProbe): Boolean
    fun focusedInput(): P0MacroFocus
    fun monotonicMs(): Long
    fun sleep(ms: Long)
}

internal object P0FocusProbeValidator {
    fun probeRegionTexts(snapshot: P0MacroSnapshot): List<P0MacroElement> {
        val box = p0FocusProbeRegion(snapshot.screenWidth, snapshot.screenHeight, snapshot.systemBottomInset)
        val region = IntRect(box[0], box[1], box[2], box[3])
        return snapshot.elements.filter { p0Normalize(it.text + it.description).isNotEmpty() && it.bounds.intersects(region) }
    }

    fun visibleSendControl(snapshot: P0MacroSnapshot): Boolean = snapshot.elements.any {
        it.bounds.centerY >= snapshot.screenHeight * 0.72 && p0Normalize(it.text + it.description).contains("发送")
    }

    fun build(snapshot: P0MacroSnapshot, sensitiveSurfaceWords: List<String>): P0FocusProbe? =
        evaluate(snapshot, sensitiveSurfaceWords).first

    fun rejectionReason(snapshot: P0MacroSnapshot, sensitiveSurfaceWords: List<String>): String =
        evaluate(snapshot, sensitiveSurfaceWords).second

    /** 放行判定与逐条失败原因共用唯一实现，杜绝两条判据漂移。 */
    private fun evaluate(snapshot: P0MacroSnapshot, sensitiveSurfaceWords: List<String>): Pair<P0FocusProbe?, String> {
        val w = snapshot.screenWidth
        val h = snapshot.screenHeight
        val aspect = h.toDouble() / w.toDouble().coerceAtLeast(1.0)
        val problems = ArrayList<String>()
        if (w < 480 || h < 800 || h <= w || aspect !in 1.4..2.7) problems += "屏幕几何异常(${w}x$h)"
        if (snapshot.blockingOverlay) problems += "存在遮挡浮层"
        if (snapshot.imeVisible) problems += "输入法窗口占屏"
        if (snapshot.systemBottomInset < 0 || snapshot.systemBottomInset > (h * 0.06).toInt()) {
            problems += "系统底部 inset 异常(${snapshot.systemBottomInset})"
        }
        if (hasSensitiveOrBlockingSurface(snapshot, sensitiveSurfaceWords)) problems += "屏上有敏感/弹窗语义"

        val titleCandidates = snapshot.elements.filter { p0Normalize(it.text).contains(P0_FILE_TRANSFER_ASSISTANT) }
        val title = titleCandidates.firstOrNull { el ->
            ConversationTitlePolicy.isTrustedForRecognition(el.source, el.confidence) &&
                el.stage == P0ElementStage.TOOLBAR &&
                ConversationTitlePolicy.isInToolbarBand(el.bounds.left, el.bounds.top, el.bounds.right, el.bounds.bottom, 0, 0, w, h)
        }
        if (title == null) {
            problems += if (titleCandidates.isEmpty()) "OCR 没识别出「$P0_FILE_TRANSFER_ASSISTANT」标题（识别抖动？）"
            else "标题命中但不可信：" + titleCandidates.joinToString("，") { "src=${it.source} conf=${it.confidence} stage=${it.stage} bounds=${it.bounds}" }
        }

        val box = p0FocusProbeRegion(w, h, snapshot.systemBottomInset)
        val region = IntRect(box[0], box[1], box[2], box[3])
        if (!region.validInScreen(w, h) || region.width < w * 0.40 || region.height < 40) problems += "候选区几何无效($region)"
        val texts = probeRegionTexts(snapshot)
        if (texts.isNotEmpty()) {
            problems += "候选区有可见文字（空白输入框才允许盲点）：" + texts.joinToString("，") { "「${it.text.take(12)}」@${it.bounds}" }
        }
        if (visibleSendControl(snapshot)) problems += "底部出现可见「发送」控件（输入框可能已有内容）"

        if (problems.isNotEmpty() || title == null) return null to problems.ifEmpty { listOf("未知（各分项均通过，疑为竞态）") }.joinToString("；")
        val probe = P0FocusProbe(
            w, h, region, region.centerX, region.centerY,
            snapshot.revision, snapshot.captureRevision, snapshot.foregroundWindowId,
            P0FocusProof(
                P0_FILE_TRANSFER_ASSISTANT, title.source, title.confidence!!, title.bounds,
                snapshot.captureRevision, snapshot.visionGeneration, snapshot.foregroundWindowId, true, true,
            ),
        )
        return probe to ""
    }

    fun revalidateForAction(
        expected: P0FocusProbe, fresh: P0MacroSnapshot, foreground: P0MacroForeground, sensitiveSurfaceWords: List<String>,
    ): P0FocusProbe {
        fun stale(msg: String) = GatewayError(
            ErrorCode.E_STALE_REF, msg, channel = "p0-wechat-prepare", retryable = false,
            extra = JSONObject().put("stage", "focus_probe_action_revalidation"),
        )
        if (!foreground.known || foreground.packageName != P0_WECHAT_PACKAGE) throw stale("动作瞬间不再是已知微信前台")
        val actual = build(fresh, sensitiveSurfaceWords) ?: throw stale("动作瞬间的标题、敏感面、遮挡或安全底栏校验失败")
        val stable = actual.screenWidth == expected.screenWidth && actual.screenHeight == expected.screenHeight &&
            actual.region == expected.region && actual.x == expected.x && actual.y == expected.y &&
            actual.snapshotRevision == expected.snapshotRevision && actual.captureRevision == actual.snapshotRevision &&
            actual.captureRevision == expected.captureRevision && actual.foregroundWindowId == expected.foregroundWindowId &&
            actual.proof.title == expected.proof.title && actual.proof.titleSource == expected.proof.titleSource &&
            actual.proof.captureRevision == actual.snapshotRevision && actual.proof.captureRevision == expected.proof.captureRevision &&
            actual.proof.foregroundWindowId == expected.proof.foregroundWindowId &&
            actual.proof.sensitiveSurfaceAbsent && actual.proof.blockingOverlayAbsent
        if (!stable || actual.proof.visionGeneration <= expected.proof.visionGeneration) {
            throw stale("动作瞬间未取得更新视觉样本，或完整 proof 已变化")
        }
        return actual
    }

    fun hasSensitiveOrBlockingSurface(snapshot: P0MacroSnapshot, sensitiveSurfaceWords: List<String>): Boolean {
        if (snapshot.blockingOverlay) return true
        // 仅扫原生 a11y 节点（真实弹窗/对话框），避免 OCR 聊天列表中「微信支付」等无关条目误报。
        val signals = snapshot.elements.filter { it.source == "a11y" }
            .map { p0Normalize(it.text + it.description) }.filter(String::isNotEmpty)
        if (SafetyPolicy.hasSensitiveSurfaceSemantics(signals, sensitiveSurfaceWords)) return true
        if (signals.any { it.contains("发送给") || it.contains("确认发送") }) return true
        val hasCancel = signals.any { it == "取消" || it.contains("拒绝") || it.contains("稍后") }
        val hasConfirm = signals.any { it == "确定" || it == "确认" || it.contains("允许") || it.contains("继续") || it.contains("去设置") }
        return hasCancel && hasConfirm
    }
}

internal object P0FixedQueryValidator {
    fun requireAllowed(
        snapshot: P0MacroSnapshot, foreground: P0MacroForeground, focus: P0MacroFocus, sensitiveSurfaceWords: List<String>,
    ) {
        val searchInput = snapshot.elements.firstOrNull {
            it.role == "input" && it.stage == P0ElementStage.SEARCH &&
                it.trustedAction(snapshot.screenWidth, snapshot.screenHeight) && it.bounds.centerY <= snapshot.screenHeight * 0.30
        }
        val targetToolbar = snapshot.elements.any {
            it.stage == P0ElementStage.TOOLBAR &&
                (it.text.replace(" ", "").contains(P0_FILE_TRANSFER_ASSISTANT) || it.description.replace(" ", "").contains(P0_FILE_TRANSFER_ASSISTANT))
        }
        if (!foreground.known || foreground.packageName != P0_WECHAT_PACKAGE ||
            snapshot.captureRevision != snapshot.revision || snapshot.foregroundWindowId < 0 ||
            snapshot.visionGeneration <= 0 || snapshot.blockingOverlay ||
            P0FocusProbeValidator.hasSensitiveOrBlockingSurface(snapshot, sensitiveSurfaceWords) ||
            searchInput == null || targetToolbar || !focus.strictReadyAt(P0ElementStage.SEARCH)
        ) throw GatewayError(
            ErrorCode.E_BLOCKED, "固定查询只允许在已验证微信搜索页和真实 editable 搜索焦点中提交",
            channel = "p0-wechat-prepare", retryable = false, extra = JSONObject().put("stage", "fixed_search_query_validation"),
        )
    }
}

internal object P0StageRefActionValidator {
    fun build(stage: P0RefStage, snapshot: P0MacroSnapshot): P0StageRefAction {
        val el = find(stage, snapshot) ?: throw GatewayError(ErrorCode.E_BLOCKED, "阶段目标不可信或区域不合法", channel = "p0-wechat-prepare")
        return P0StageRefAction(stage, p0Normalize(el.text + el.description), snapshot.screenWidth, snapshot.screenHeight, snapshot.revision, snapshot.visionGeneration)
    }

    fun revalidate(
        expected: P0StageRefAction, fresh: P0MacroSnapshot, foreground: P0MacroForeground, sensitiveSurfaceWords: List<String>,
    ): P0MacroElement {
        fun stale(msg: String) = GatewayError(ErrorCode.E_STALE_REF, msg, channel = "p0-wechat-prepare")
        if (!foreground.known || foreground.packageName != P0_WECHAT_PACKAGE) throw stale("阶段点击前台已变化")
        if (fresh.blockingOverlay || P0FocusProbeValidator.hasSensitiveOrBlockingSurface(fresh, sensitiveSurfaceWords)) {
            throw stale("阶段点击前出现敏感面、弹窗或遮挡")
        }
        if (fresh.screenWidth != expected.screenWidth || fresh.screenHeight != expected.screenHeight ||
            fresh.revision != expected.snapshotRevision || fresh.captureRevision != fresh.revision ||
            fresh.foregroundWindowId < 0 || fresh.visionGeneration <= expected.visionGeneration
        ) throw stale("阶段点击没有取得更新视觉样本，或页面 proof 已变化")
        if (expected.stage in setOf(P0RefStage.SEARCH_ENTRY, P0RefStage.INPUT_FIELD) && fresh.imeVisible) {
            throw stale("阶段点击要求 IME 不可见")
        }
        val actual = find(expected.stage, fresh) ?: throw stale("阶段目标在 fresh vision 中不再可信")
        if (p0Normalize(actual.text + actual.description) != expected.expectedText) throw stale("阶段目标文本已变化")
        return actual
    }

    fun find(stage: P0RefStage, snapshot: P0MacroSnapshot): P0MacroElement? {
        val w = snapshot.screenWidth
        val h = snapshot.screenHeight
        return snapshot.elements.filter { el ->
            if (!el.trustedAction(w, h)) return@filter false
            val sig = p0Normalize(el.text + el.description)
            when (stage) {
                P0RefStage.SEARCH_ENTRY -> el.stage == P0ElementStage.SEARCH &&
                    (p0Normalize(el.text) == "搜索" || p0Normalize(el.description) == "搜索") && el.bounds.centerY <= h * 0.30
                P0RefStage.TARGET_CONVERSATION -> el.stage == P0ElementStage.CONTENT &&
                    (p0Normalize(el.text) == P0_FILE_TRANSFER_ASSISTANT || p0Normalize(el.description) == P0_FILE_TRANSFER_ASSISTANT) &&
                    el.bounds.centerY in (h * 0.12).toInt()..(h * 0.85).toInt() &&
                    !(el.bounds.centerY <= h * 0.22 && el.bounds.centerX in (w * 0.3).toInt()..(w * 0.7).toInt())
                P0RefStage.INPUT_FIELD -> el.stage == P0ElementStage.BOTTOM_INPUT &&
                    (el.role == "input" || sig.contains("输入消息") || sig.contains("说点什么")) &&
                    el.bounds.centerY in (h * 0.75).toInt()..(h * 0.98).toInt()
            }
        }.minByOrNull { it.bounds.centerY }
    }
}

internal data class P0WeChatPrepareConfig(
    val searchSurfaceTimeoutMs: Long = 8_000,
    val targetTimeoutMs: Long = 8_000,
    val conversationTimeoutMs: Long = 8_000,
    val focusTimeoutMs: Long = 5_000,
    val pollIntervalMs: Long = 150,
    val stableSamples: Int = 2,
    val sensitiveSurfaceWords: List<String> = emptyList(),
    val perceptionRetryAttempts: Int = 3,
    val perceptionRetryDelayMs: Long = 800,
)

internal data class P0WeChatPrepareResult(
    val ready: Boolean, val packageName: String, val conversation: String,
    val focusedInputFingerprint: String, val stableSamples: Int,
    val usedCoordinateFallback: Boolean, val imeOnlyIdentity: Boolean = false,
) {
    fun toJson(): JSONObject = JSONObject()
        .put("name", P0_PREPARE_MACRO_NAME).put("ready", ready).put("foreground_known", true)
        .put("package", packageName).put("conversation", conversation)
        .put("input_focused", !imeOnlyIdentity).put("input_editable", !imeOnlyIdentity)
        .put("ime_active", true).put("input_connection_available", true)
        .put("focused_input_fingerprint", focusedInputFingerprint).put("stable_samples", stableSamples)
        .put("coordinate_fallback_used", usedCoordinateFallback)
        .put("identity_source", if (imeOnlyIdentity) "ime_only" else "a11y")
}

internal class P0WeChatPrepareMacro(
    private val adapter: P0WeChatPrepareAdapter,
    private val config: P0WeChatPrepareConfig = P0WeChatPrepareConfig(),
) {
    init {
        require(config.stableSamples >= 2) { "focused fingerprint 至少连续采样两次" }
        require(config.pollIntervalMs > 0) { "pollIntervalMs 必须为正数" }
        require(config.perceptionRetryAttempts >= 1) { "perceptionRetryAttempts 至少为 1" }
    }

    fun run(): P0WeChatPrepareResult {
        requireWeChatForeground(initial = true)
        var current = requireRecognizedEntryWithRetry(adapter.snapshot())

        if (!isConversationSurface(current)) {
            if (P0StageRefActionValidator.find(P0RefStage.TARGET_CONVERSATION, current) != null) {
                clickOrFail(current, P0RefStage.TARGET_CONVERSATION, "目标会话")
            } else {
                P0StageRefActionValidator.find(P0RefStage.SEARCH_ENTRY, current)
                    ?: throw macroError(ErrorCode.E_NOT_FOUND, "微信当前页没有可验证的搜索入口", "search_entry")
                clickOrFail(current, P0RefStage.SEARCH_ENTRY, "搜索入口")
                waitSnapshot("search_surface", "微信搜索页", config.searchSurfaceTimeoutMs, ::isSearchSurface)
                if (!adapter.enterFixedFileTransferQuery()) {
                    throw macroError(ErrorCode.E_VERIFY_FAIL, "固定文件传输助手查询提交失败", "fixed_search_query")
                }
                val targetSurface = waitSnapshot("target_conversation", "文件传输助手目标会话", config.targetTimeoutMs) {
                    P0StageRefActionValidator.find(P0RefStage.TARGET_CONVERSATION, it) != null
                }
                clickOrFail(targetSurface, P0RefStage.TARGET_CONVERSATION, "目标会话")
            }
            current = waitSnapshot("conversation_surface", "文件传输助手会话页", config.conversationTimeoutMs, ::isConversationSurface)
        }

        val alreadyFocused = adapter.focusedInput().takeIf { it.strictReadyAt(P0ElementStage.BOTTOM_INPUT) }
        var usedCoordinateFallback = false
        if (alreadyFocused == null) {
            if (P0StageRefActionValidator.find(P0RefStage.INPUT_FIELD, current) != null) {
                clickOrFail(current, P0RefStage.INPUT_FIELD, "输入框")
            } else {
                val (planned, rejection) = buildFocusProbeWithRetry(current)
                val probe = planned ?: throw macroError(
                    ErrorCode.E_BLOCKED, "空白输入框没有 ref，且盲点前置校验失败：$rejection", "focus_probe_validation",
                )
                requireWeChatForeground(initial = false)
                val currentProbe = P0FocusProbeValidator.revalidateForAction(
                    probe, adapter.forceFreshVision(), adapter.foreground(), config.sensitiveSurfaceWords,
                )
                usedCoordinateFallback = true
                if (!adapter.probeFocus(currentProbe)) {
                    throw macroError(ErrorCode.E_VERIFY_FAIL, "唯一一次输入框相对坐标聚焦探针未生效", "focus_probe")
                }
            }
        }

        val firstFocus = alreadyFocused ?: waitForReadyFocus()
        val fingerprint = requireStableFingerprint(firstFocus)

        requireWeChatForeground(initial = false)
        val finalSurface = adapter.forceFreshVision()
        requireSnapshotGeometry(finalSurface)
        if (!isConversationSurface(finalSurface) || hasSensitive(finalSurface)) {
            throw macroError(ErrorCode.E_STALE_REF, "输入框聚焦后文件传输助手会话身份已变化，或出现敏感面/弹窗/遮挡", "final_conversation")
        }
        val finalFocus = adapter.focusedInput()
        if (!finalFocus.readyAt(P0ElementStage.BOTTOM_INPUT, P0_WECHAT_PACKAGE) ||
            finalFocus.a11yNodeReady != firstFocus.a11yNodeReady || finalFocus.fingerprint != fingerprint
        ) throw macroError(ErrorCode.E_STALE_REF, "最终复核时 focused input fingerprint 或 InputConnection 已变化", "final_focus")

        return P0WeChatPrepareResult(
            true, P0_WECHAT_PACKAGE, P0_FILE_TRANSFER_ASSISTANT, fingerprint, config.stableSamples,
            usedCoordinateFallback, finalFocus.degradedAt(P0ElementStage.BOTTOM_INPUT, P0_WECHAT_PACKAGE),
        )
    }

    private fun waitForReadyFocus(): P0MacroFocus {
        val started = adapter.monotonicMs()
        var last = adapter.focusedInput()
        while (!last.readyAt(P0ElementStage.BOTTOM_INPUT, P0_WECHAT_PACKAGE)) {
            if (adapter.monotonicMs() - started >= config.focusTimeoutMs) {
                val missing = buildList {
                    if (!last.imeActive) add("IME 未激活")
                    if (!last.inputConnectionAvailable) add("InputConnection 不可用")
                    if (last.fingerprint.isNullOrBlank()) add("focused fingerprint 为空")
                    if (last.imeReady && last.sessionPackage != P0_WECHAT_PACKAGE) add("IME 会话不属于微信（session=${last.sessionPackage ?: "未知"}）")
                    if (!last.a11yNodeReady && !last.a11yAbsent) {
                        add("a11y 焦点证据错配（nodePresent=${last.nodePresent} focused=${last.focused} editable=${last.editable} stage=${last.stage} node=${last.nodeSummary ?: "未知"}）")
                    } else if (last.a11yNodeReady && last.stage != P0ElementStage.BOTTOM_INPUT) {
                        add("焦点不是底部聊天输入框（stage=${last.stage}）")
                    }
                }.joinToString("、")
                throw macroError(ErrorCode.E_TIMEOUT, "输入框焦点后置条件超时：$missing", "focus_ready")
            }
            requireWeChatForeground(initial = false)
            adapter.sleep(config.pollIntervalMs)
            last = adapter.focusedInput()
        }
        return last
    }

    private fun requireStableFingerprint(first: P0MacroFocus): String {
        val expected = first.fingerprint!!
        repeat(config.stableSamples - 1) {
            requireWeChatForeground(initial = false)
            adapter.sleep(config.pollIntervalMs)
            val next = adapter.focusedInput()
            if (!next.readyAt(P0ElementStage.BOTTOM_INPUT, P0_WECHAT_PACKAGE) ||
                next.a11yNodeReady != first.a11yNodeReady || next.fingerprint != expected
            ) throw macroError(ErrorCode.E_STALE_REF, "连续采样时 focused input fingerprint 或 InputConnection 发生变化", "focus_stability")
        }
        return expected
    }

    private fun waitSnapshot(stage: String, label: String, timeoutMs: Long, pred: (P0MacroSnapshot) -> Boolean): P0MacroSnapshot {
        val started = adapter.monotonicMs()
        while (true) {
            requireWeChatForeground(initial = false)
            val cur = adapter.snapshot()
            requireSnapshotGeometry(cur)
            if (hasSensitive(cur)) throw macroError(ErrorCode.E_BLOCKED, "微信导航过程中出现敏感语义或弹窗，拒绝继续", "navigation_surface")
            if (pred(cur)) return cur
            if (adapter.monotonicMs() - started >= timeoutMs) throw macroError(ErrorCode.E_TIMEOUT, "$label 后置条件超时", stage)
            adapter.sleep(config.pollIntervalMs)
        }
    }

    private fun requireWeChatForeground(initial: Boolean) {
        val fg = adapter.foreground()
        if (fg.known && fg.packageName == P0_WECHAT_PACKAGE) return
        throw macroError(
            if (initial) ErrorCode.E_BLOCKED else ErrorCode.E_STALE_REF,
            if (initial) "准备宏要求已知微信前台" else "准备宏执行中不再是已知微信前台",
            if (initial) "initial_foreground" else "foreground_changed",
        )
    }

    private fun requireSnapshotGeometry(s: P0MacroSnapshot) {
        if (s.screenWidth < 480 || s.screenHeight < 800) {
            throw macroError(ErrorCode.E_BLOCKED, "微信快照缺少可信屏幕尺寸，拒绝导航或坐标探针", "snapshot_geometry")
        }
    }

    private fun requireRecognizedEntryWithRetry(initial: P0MacroSnapshot): P0MacroSnapshot {
        var snap = initial
        repeat(config.perceptionRetryAttempts) { attempt ->
            requireSnapshotGeometry(snap)
            try {
                if (hasSensitive(snap)) throw macroError(ErrorCode.E_BLOCKED, "微信当前页命中敏感语义或弹窗，拒绝开始导航", "sensitive_entry")
                val ok = isConversationSurface(snap) || hasTopTitle(snap, "微信") ||
                    (isSearchSurface(snap) && P0StageRefActionValidator.find(P0RefStage.TARGET_CONVERSATION, snap) != null)
                if (!ok) throw macroError(ErrorCode.E_BLOCKED, "无法确认微信当前页属于宏允许的非敏感页面", "unrecognized_entry")
                return snap
            } catch (e: GatewayError) {
                if (attempt == config.perceptionRetryAttempts - 1) throw e
                adapter.sleep(config.perceptionRetryDelayMs)
                snap = adapter.forceFreshVision()
            }
        }
        error("unreachable")
    }

    private fun buildFocusProbeWithRetry(initial: P0MacroSnapshot): Pair<P0FocusProbe?, String> {
        var snap = initial
        var lastReason = "原因不可得"
        repeat(config.perceptionRetryAttempts) { attempt ->
            P0FocusProbeValidator.build(snap, config.sensitiveSurfaceWords)?.let { return it to "" }
            lastReason = P0FocusProbeValidator.rejectionReason(snap, config.sensitiveSurfaceWords)
            if (attempt < config.perceptionRetryAttempts - 1) {
                adapter.sleep(config.perceptionRetryDelayMs)
                snap = adapter.forceFreshVision()
            }
        }
        return null to lastReason
    }

    private fun clickOrFail(snapshot: P0MacroSnapshot, stage: P0RefStage, label: String) {
        if (!adapter.clickStage(P0StageRefActionValidator.build(stage, snapshot))) {
            throw macroError(ErrorCode.E_VERIFY_FAIL, "$label ref 点击未生效", "click_$label")
        }
    }

    private fun isSearchSurface(s: P0MacroSnapshot): Boolean = s.screenHeight > 0 && s.elements.any {
        it.trustedAction(s.screenWidth, s.screenHeight) && it.stage == P0ElementStage.SEARCH &&
            it.bounds.centerY <= s.screenHeight * 0.3 &&
            (it.role == "input" || p0Normalize(it.text) == "取消" || p0Normalize(it.description) == "取消")
    }

    private fun isConversationSurface(s: P0MacroSnapshot): Boolean = s.screenWidth > 0 && s.screenHeight > 0 && s.elements.any {
        (p0Normalize(it.text).contains(P0_FILE_TRANSFER_ASSISTANT) || p0Normalize(it.description).contains(P0_FILE_TRANSFER_ASSISTANT)) &&
            it.trustedRecognition(s.screenWidth, s.screenHeight) && it.stage == P0ElementStage.TOOLBAR &&
            ConversationTitlePolicy.isInToolbarBand(it.bounds.left, it.bounds.top, it.bounds.right, it.bounds.bottom, 0, 0, s.screenWidth, s.screenHeight)
    }

    private fun hasTopTitle(s: P0MacroSnapshot, title: String): Boolean = s.elements.any {
        (p0Normalize(it.text) == title || p0Normalize(it.description) == title) &&
            it.trustedRecognition(s.screenWidth, s.screenHeight) && it.stage == P0ElementStage.TOOLBAR &&
            ConversationTitlePolicy.isInToolbarBand(it.bounds.left, it.bounds.top, it.bounds.right, it.bounds.bottom, 0, 0, s.screenWidth, s.screenHeight)
    }

    private fun hasSensitive(s: P0MacroSnapshot) = P0FocusProbeValidator.hasSensitiveOrBlockingSurface(s, config.sensitiveSurfaceWords)

    private fun macroError(code: ErrorCode, message: String, stage: String) = GatewayError(
        code, message, channel = "p0-wechat-prepare", retryable = false,
        fallback = "停止本测试腿；不要盲点或手工补步骤", extra = JSONObject().put("stage", stage),
    )
}

// ---------- 宏返回后的强 fresh 终验与目标证据记录 ----------

internal data class P0PreparedTargetFinalState(
    val foreground: P0MacroForeground, val snapshot: P0MacroSnapshot, val focused: P0MacroFocus,
    val focusedBounds: IntRect?, val uiFocusedInputId: String?, val uiFocusedBounds: IntRect?,
    val imeFocusedInputId: String?, val imeSessionPackage: String?,
    val inputProofRevision: Long, val inputProofWindowId: Int,
    val inputProofNodeId: String?, val inputProofImeSessionId: String?, val inputProofBounds: IntRect?,
)

internal data class P0ValidatedPreparedTarget(
    val label: String, val packageName: String, val identity: FocusIdentity, val bounds: IntRect?,
)

internal object P0PreparedTargetRecorderValidator {
    fun validate(result: P0WeChatPrepareResult, state: P0PreparedTargetFinalState, sensitiveSurfaceWords: List<String>): P0ValidatedPreparedTarget {
        val snap = state.snapshot
        val w = snap.screenWidth
        val h = snap.screenHeight
        val exactTitle = snap.elements.any { el ->
            (el.text.trim().contains(P0_FILE_TRANSFER_ASSISTANT) || el.description.trim().contains(P0_FILE_TRANSFER_ASSISTANT)) &&
                ConversationTitlePolicy.isTrustedForRecognition(el.source, el.confidence) && el.stage == P0ElementStage.TOOLBAR &&
                ConversationTitlePolicy.isInToolbarBand(el.bounds.left, el.bounds.top, el.bounds.right, el.bounds.bottom, 0, 0, w, h)
        }
        val stableProof = snap.captureRevision == snap.revision && snap.captureRevision == state.inputProofRevision &&
            snap.foregroundWindowId >= 0 && snap.foregroundWindowId == state.inputProofWindowId && snap.visionGeneration > 0
        val identity = FocusIdentity.of(state.uiFocusedInputId, state.imeFocusedInputId)
        val imeValid = identity != null && state.imeFocusedInputId == state.inputProofImeSessionId &&
            state.imeFocusedInputId == state.focused.fingerprint && state.imeFocusedInputId == result.focusedInputFingerprint &&
            state.imeSessionPackage == P0_WECHAT_PACKAGE
        val sourceValid = when (identity?.source) {
            IdentitySource.A11Y -> state.uiFocusedInputId == state.inputProofNodeId &&
                state.focused.strictReadyAt(P0ElementStage.BOTTOM_INPUT) &&
                state.focusedBounds != null && state.focusedBounds.validInScreen(w, h) &&
                state.focusedBounds.centerY >= h * 0.75 &&
                state.uiFocusedBounds == state.focusedBounds && state.focusedBounds == state.inputProofBounds &&
                !result.imeOnlyIdentity
            IdentitySource.IME_ONLY -> state.inputProofNodeId.isNullOrBlank() &&
                state.uiFocusedBounds == null && state.focusedBounds == null && state.inputProofBounds == null &&
                state.focused.degradedReadyAt(P0_WECHAT_PACKAGE) && result.imeOnlyIdentity
            IdentitySource.IME_CURSOR_ANCHOR, null -> false
        }
        val ok = stableProof && exactTitle && !snap.blockingOverlay &&
            !P0FocusProbeValidator.hasSensitiveOrBlockingSurface(snap, sensitiveSurfaceWords) &&
            result.ready && result.packageName == P0_WECHAT_PACKAGE && result.conversation == P0_FILE_TRANSFER_ASSISTANT &&
            state.foreground.known && state.foreground.packageName == P0_WECHAT_PACKAGE && imeValid && sourceValid
        if (!ok) throw GatewayError(
            ErrorCode.E_STALE_REF, "准备宏返回后的强 fresh 会话、标题、焦点或窗口 proof 已变化",
            channel = "p0-wechat-prepare", retryable = false,
        )
        return P0ValidatedPreparedTarget(
            P0_FILE_TRANSFER_ASSISTANT, P0_WECHAT_PACKAGE, identity!!,
            state.focusedBounds.takeIf { identity.source == IdentitySource.A11Y },
        )
    }

    fun validateAndRecord(
        result: P0WeChatPrepareResult, state: P0PreparedTargetFinalState,
        sensitiveSurfaceWords: List<String>, record: (P0ValidatedPreparedTarget) -> Unit,
    ): P0ValidatedPreparedTarget = validate(result, state, sensitiveSurfaceWords).also(record)
}
