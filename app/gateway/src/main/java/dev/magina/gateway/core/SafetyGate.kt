package dev.magina.gateway.core

import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

data class SafetyContext(
    val packageName: String,
    val activityName: String,
    val revision: Long,
    val foregroundKnown: Boolean = packageName.isNotEmpty(),
    val identityBootstrapped: Boolean = false,
    val sameAppMultiWindow: Boolean = false,
    val target: SafetyTarget? = null,
)

data class SafetyTarget(
    val ref: String? = null, val text: String = "", val description: String = "",
    val bounds: String = "", val source: String = "",
    val focusIdentity: FocusIdentity? = null, val focusedInputBounds: String? = null,
    val inputCommitEvidence: InputCommitEvidence? = null, val preparedTargetEvidence: PreparedTargetEvidence? = null,
    val windowPane: String? = null,
)

enum class RiskTier { IRREVERSIBLE, RETRACTABLE }

sealed interface SafetyDecision {
    data object Allowed : SafetyDecision
    data class ConfirmationRequired(
        val toolName: String, val action: String, val initialPackage: String,
        val actionSummary: String, val evidence: List<String>, val argsFingerprint: String,
        val riskTier: RiskTier, val inputLength: Int? = null, val inputSha256: String? = null,
    ) : SafetyDecision {
        fun cardText(confirmationId: String): String = buildString {
            require(confirmationId.isNotBlank()) { "confirmationId 不能为空" }
            append("确认编号：").append(confirmationId).append('\n').append(actionSummary)
            evidence.forEach { append('\n').append(it) }
            append("\n参数指纹：").append(argsFingerprint.take(12))
        }
    }
    data class Blocked(val code: ErrorCode, val reason: String) : SafetyDecision
}

/** 纯 Kotlin 风险判定（danger_words→I 级、send_words→II 级、action_confirm_words→I 级）。 */
class SafetyPolicy(
    private val irreversibleWords: List<String> = DEFAULT_IRREVERSIBLE_WORDS,
    private val retractableWords: List<String> = DEFAULT_RETRACTABLE_WORDS,
    private val sensitiveTargets: List<String> = emptyList(),
    private val actionConfirmWords: List<String> = DEFAULT_ACTION_CONFIRM_WORDS,
) {
    fun assess(toolName: String, level: Level, args: JSONObject, context: SafetyContext): SafetyDecision {
        val enterPressed = toolName == "press_key" && args.optString("key").equals("enter", ignoreCase = true)
        if (enterPressed) {
            val t = context.target; val id = t?.focusIdentity; val input = t?.inputCommitEvidence; val prep = t?.preparedTargetEvidence
            if (context.sameAppMultiWindow && (id?.source == IdentitySource.IME_ONLY || t?.focusedInputBounds == null || t.windowPane.isNullOrBlank())) {
                return SafetyDecision.Blocked(ErrorCode.E_BLOCKED, "同应用多窗口下缺少输入框几何或窗格归属，拒绝盲按 Enter；请改用 ui_action 点击目标窗口内的具体按钮")
            }
            val baseOk = id != null && input != null && input.identity == id &&
                FocusIdentity.boundsConsistent(id.source, t.focusedInputBounds) && (!id.degraded || input.readbackVerified)
            val prepOk = prep == null || (prep.label.isNotBlank() && prep.packageName == context.packageName && prep.identity == id && prep.bounds == t.focusedInputBounds)
            if (!baseOk || !prepOk) return SafetyDecision.Blocked(ErrorCode.E_BLOCKED, "当前焦点输入框缺少有效的短时输入证据或目标会话证据不匹配，拒绝按下 Enter")
        }

        var tier: RiskTier? = null
        val dynamicReason = when {
            enterPressed -> { tier = enterTier(context); "按下 Enter，可能发送或提交当前输入内容" }
            toolName == "ui_action" && args.optString("action") in setOf("click", "long_click") -> {
                val label = listOf(context.target?.text, context.target?.description).filterNotNull().joinToString(" ").trim()
                sensitiveTargets.firstOrNull { matchesWord(label, it) }?.let {
                    return SafetyDecision.Blocked(ErrorCode.E_BLOCKED, "点击目标命中敏感黑名单（“$it”），拒绝执行")
                }
                val hit = (irreversibleWords + retractableWords + actionConfirmWords).firstOrNull { matchesWord(label, it) }
                when {
                    hit != null -> { tier = tierOf(hit); "${args.optString("action")} 危险目标（命中“$hit”）" }
                    label.isBlank() -> { tier = RiskTier.IRREVERSIBLE; "${args.optString("action")} 目标无文本/描述（纯图标按 fail-closed 要求确认）" }
                    else -> null
                }
            }
            else -> null
        }

        if (dynamicReason == null && level != Level.D) return SafetyDecision.Allowed
        val resolvedTier = tier ?: RiskTier.IRREVERSIBLE
        return SafetyDecision.ConfirmationRequired(
            toolName, if (toolName == "press_key") args.optString("key") else args.optString("action"),
            context.packageName, "工具：$toolName\n动作：${dynamicReason ?: "工具静态风险等级为 D"}",
            confirmationEvidence(toolName, args, context, resolvedTier), fingerprint(args), resolvedTier,
            context.target?.inputCommitEvidence?.length, context.target?.inputCommitEvidence?.sha256,
        )
    }

    internal fun isRetractableSendLabel(label: String): Boolean {
        val trimmed = label.trim()
        if (trimmed.isEmpty() || sensitiveTargets.any { matchesWord(trimmed, it) }) return false
        val hit = (irreversibleWords + retractableWords + actionConfirmWords).firstOrNull { matchesWord(trimmed, it) } ?: return false
        return tierOf(hit) == RiskTier.RETRACTABLE
    }

    internal fun containsProtectedActionKeyword(text: String): Boolean {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return false
        val normText = TextNorm.ocr(trimmed)
        return (sensitiveTargets + irreversibleWords + retractableWords + actionConfirmWords).any { w ->
            w.isNotBlank() && (trimmed.contains(w, ignoreCase = true) || TextNorm.ocr(w).let { nw -> nw.isNotEmpty() && normText.contains(nw) })
        }
    }

    private fun matchesWord(label: String, word: String) = word.isNotBlank() && (
        label.contains(word, ignoreCase = true) ||
            TextNorm.foldTraditionalToSimplified(label).contains(TextNorm.foldTraditionalToSimplified(word), ignoreCase = true)
        )

    private fun tierOf(word: String) = if (retractableWords.any { it.equals(word, ignoreCase = true) }) RiskTier.RETRACTABLE else RiskTier.IRREVERSIBLE

    private fun enterTier(ctx: SafetyContext): RiskTier {
        val signals = listOfNotNull(ctx.target?.preparedTargetEvidence?.label, ctx.target?.text, ctx.target?.description).filter(String::isNotBlank)
        return if (hasSensitiveSurfaceSemantics(signals, sensitiveTargets)) RiskTier.IRREVERSIBLE else RiskTier.RETRACTABLE
    }

    private fun confirmationEvidence(tool: String, args: JSONObject, ctx: SafetyContext, tier: RiskTier) = buildList {
        add(ConfirmNotificationContent.tierEvidenceLine(tier, ctx.packageName))
        val actDesc = if (ctx.identityBootstrapped) "Activity 未知（服务重启后由窗口自举的包级身份）" else ctx.activityName.ifEmpty { "未知" }
        add("前台：${ctx.packageName.ifEmpty { "未知" }} / $actDesc")
        val t = ctx.target
        fun addInput(i: InputCommitEvidence) { add("实际输入预览：${i.preview}"); add("输入长度：${i.length}"); add("输入 SHA-256：${i.sha256}") }
        when {
            tool == "ui_action" && t != null -> {
                add("目标：ref=${t.ref} text=${t.text.take(40)} desc=${t.description.take(40)}")
                add("位置：${t.bounds} source=${t.source}")
                t.preparedTargetEvidence?.let { add("目标会话：${it.label}") }
                t.windowPane?.takeIf(String::isNotBlank)?.let { add("所在窗口：${paneDisplayName(it)}") }
                t.inputCommitEvidence?.let(::addInput)
            }
            tool == "press_key" -> {
                val id = t?.focusIdentity
                add("按键：${args.optString("key")}")
                add("目标会话：${t?.preparedTargetEvidence?.label ?: "未绑定会话标题，请核对屏幕"}")
                t?.windowPane?.takeIf(String::isNotBlank)?.let { add("所在窗口：${paneDisplayName(it)}") }
                when (id?.source) {
                    IdentitySource.A11Y -> { add("焦点输入：${id.a11yInputId}"); add("焦点位置：${t.focusedInputBounds ?: "不可识别"}") }
                    IdentitySource.IME_CURSOR_ANCHOR -> {
                        add("焦点输入：a11y 节点被应用屏蔽，已由 IME 光标锚点归属窗口 #${id.cursorAnchorWindowId}")
                        add("焦点位置：${t.focusedInputBounds ?: "不可识别"}")
                        add("IME 会话：${id.imeSessionId}")
                        add("落框验证：OCR 读回${if (t.inputCommitEvidence?.readbackVerified == true) "已通过" else "未通过"}")
                    }
                    IdentitySource.IME_ONLY -> {
                        add("焦点输入：a11y 不可见（App 屏蔽无障碍树），已降级为 IME 单命名空间")
                        add("IME 会话：${id.imeSessionId}")
                        add("落框验证：OCR 读回${if (t.inputCommitEvidence?.readbackVerified == true) "已通过" else "未通过"}")
                    }
                    null -> add("焦点输入：不可识别")
                }
                t?.inputCommitEvidence?.let(::addInput)
            }
            else -> {
                val keys = args.keys().asSequence().toList().sorted()
                add("关键参数：${keys.joinToString(", ") { k -> if (k.lowercase() in setOf("text", "message", "content")) "$k=<${args.opt(k)?.toString()?.length ?: 0}字符>" else "$k=${args.opt(k)?.toString()?.take(60).orEmpty()}" }}")
            }
        }
    }

    companion object {
        internal val DEFAULT_IRREVERSIBLE_WORDS = listOf(
            "删除", "清空", "移除", "卸载", "支付", "付款", "转账", "确认交易", "立即购买", "提交订单",
            "注销", "退出登录", "解绑", "修改密码", "安装", "格式化", "恢复出厂",
        )
        internal val DEFAULT_RETRACTABLE_WORDS = listOf("发送", "发布", "发表", "评论", "回复")
        internal val DEFAULT_ACTION_CONFIRM_WORDS = listOf("确认", "确定", "提交", "下单", "购买", "结算", "去结算", "同意", "授权", "允许")

        private fun paneDisplayName(p: String) = when (p) { "left" -> "左侧窗口"; "right" -> "右侧窗口"; "top" -> "上方窗口"; "bottom" -> "下方窗口"; "middle" -> "中间窗口"; else -> p }

        internal fun hasSensitiveSurfaceSemantics(signals: Iterable<String>, extra: Iterable<String> = emptyList()): Boolean {
            val words = (DEFAULT_IRREVERSIBLE_WORDS + extra + listOf("密码", "收款", "风险", "警告")).filter(String::isNotBlank).distinct()
            return signals.any { s -> words.any { w -> s.contains(w, ignoreCase = true) } }
        }

        fun fingerprint(args: JSONObject): String = sha256Hex(canonicalJson(args))

        private fun canonicalJson(v: Any?): String = when (v) {
            null, JSONObject.NULL -> "null"
            is JSONObject -> v.keys().asSequence().toList().sorted().joinToString(",", "{", "}") { "${JSONObject.quote(it)}:${canonicalJson(v.opt(it))}" }
            is JSONArray -> (0 until v.length()).joinToString(",", "[", "]") { canonicalJson(v.opt(it)) }
            is Number, is Boolean -> v.toString()
            else -> JSONObject.quote(v.toString())
        }
    }
}

data class IntentConfirmationResult(val allowed: Boolean, val channel: ApprovalChannel?, val confirmationId: String, val nonce: String)

class SemanticIntentConfig(
    val timing: IntentApprovalTiming = IntentApprovalTiming(),
    val dependenciesForTier: (RiskTier) -> IntentApprovalDependencies,
    val clock: () -> Long = { System.nanoTime() / 1_000_000L },
    val sleep: (Long) -> Unit = { Thread.sleep(it) },
    val foregroundPollIntervalMs: Long = 250L,
    val intentIdGenerator: () -> String = { UUID.randomUUID().toString() },
    val confirmationIdGenerator: () -> String,
    val nonceGenerator: () -> String = ConfirmApprovalArbiter::newNonce,
    val intentConfirmer: (SafetyDecision.ConfirmationRequired, ApprovalIntent, String, String) -> IntentConfirmationResult,
    val currentForegroundPackage: () -> String?,
    val installRebuiltEvidence: (ApprovalIntent, EvidenceRebuild.Rebuilt) -> Boolean,
    val onAuditNote: (String) -> Unit = {},
    val disableForegroundWait: () -> Boolean = { false },
) {
    init { require(foregroundPollIntervalMs > 0) { "foregroundPollIntervalMs 必须大于 0" } }
}

/** 一次性安全门：确认不产出可重放令牌，复核通过后才触达 executor。 */
class SafetyGate(
    private val policy: SafetyPolicy,
    private val confirmer: (SafetyDecision.ConfirmationRequired) -> Boolean,
    private val contextProvider: (JSONObject) -> SafetyContext,
    private val onExecutionFailure: (Throwable) -> Unit,
    private val afterConfirmationAllowed: (String, JSONObject, SafetyContext) -> Unit = { _, _, _ -> },
    private val afterExecutionSuccess: (String, SafetyContext) -> Unit = { _, _ -> },
    private val onStaleAfterApproval: (String, SafetyContext) -> Unit = { _, _ -> },
    private val semanticIntent: SemanticIntentConfig? = null,
) {
    fun <T> execute(toolName: String, level: Level, args: JSONObject, executor: (JSONObject, SafetyContext) -> T): T {
        val frozen = deepCopy(args); val initFp = SafetyPolicy.fingerprint(frozen)
        val initCtx = contextProvider(deepCopy(frozen))
        requireKnownForeground(toolName, level, initCtx)
        val decision = policy.assess(toolName, level, deepCopy(frozen), initCtx)

        val validatedCtx = when (decision) {
            SafetyDecision.Allowed -> initCtx
            is SafetyDecision.Blocked -> throw GatewayError(decision.code, decision.reason)
            is SafetyDecision.ConfirmationRequired -> try {
                val cfg = semanticIntent
                val intent = cfg?.let { buildIntent(toolName, decision, initCtx, it.intentIdGenerator(), it.clock()) }
                if (cfg != null && intent != null) executeSemantic(toolName, level, args, frozen, initFp, initCtx, decision, intent, cfg)
                else executeStrict(toolName, level, args, frozen, initFp, initCtx, decision)
            } catch (e: GatewayError) {
                if (e.code == ErrorCode.E_STALE_REF) runCatching { onStaleAfterApproval(toolName, initCtx) }
                throw e
            }
        }

        val result = try { executor(deepCopy(frozen), validatedCtx) } catch (e: Throwable) {
            val safetyFail = e is GatewayError && e.code in setOf(ErrorCode.E_STALE_REF, ErrorCode.E_BLOCKED, ErrorCode.E_CONFIRM_REQUIRED, ErrorCode.E_CONFIRM_TIMEOUT)
            if (!safetyFail) runCatching { onExecutionFailure(e) }
            throw e
        }
        afterExecutionSuccess(toolName, validatedCtx)
        return result
    }

    private fun executeStrict(
        tool: String, level: Level, args: JSONObject, frozen: JSONObject,
        initFp: String, initCtx: SafetyContext, dec: SafetyDecision.ConfirmationRequired,
    ): SafetyContext {
        if (!confirmer(dec)) throw deniedError(tool)
        if (SafetyPolicy.fingerprint(args) != initFp) stale("确认后工具参数已变化")
        afterConfirmationAllowed(tool, deepCopy(frozen), initCtx)
        val cur = readContextOrStale(frozen)
        requireKnownForeground(tool, level, cur)
        validateStrict(tool, frozen, initCtx, cur)
        return cur
    }

    private fun executeSemantic(
        tool: String, level: Level, args: JSONObject, frozen: JSONObject, initFp: String,
        initCtx: SafetyContext, dec: SafetyDecision.ConfirmationRequired, intent: ApprovalIntent, cfg: SemanticIntentConfig,
    ): SafetyContext {
        val deps = cfg.dependenciesForTier(dec.riskTier)
        val initInput = requireNotNull(initCtx.target?.inputCommitEvidence)
        val initPrep = requireNotNull(initCtx.target?.preparedTargetEvidence)
        val cid = cfg.confirmationIdGenerator(); val nonce = cfg.nonceGenerator()
        val store = IntentApprovalStore(intent, cid, nonce, cfg.timing, cfg.clock)

        return try {
            val out = cfg.intentConfirmer(dec, intent, cid, nonce)
            if (!out.allowed) { store.decide(out.confirmationId, out.nonce, false); throw deniedError(tool) }
            if (out.channel != ApprovalChannel.OVERLAY) throw GatewayError(ErrorCode.E_BLOCKED, "仅可见确认卡允许批准危险操作：$tool", "overlay", fallback = "按站规收尾，不要从非确认卡通道批准危险动作")
            when (store.decide(out.confirmationId, out.nonce, true)) {
                IntentApprovalOutcome.APPROVED -> Unit
                IntentApprovalOutcome.EXPIRED -> throw GatewayError(ErrorCode.E_CONFIRM_TIMEOUT, "带内确认已超时", "overlay", fallback = SafetyFallbacks.CONFIRM_TIMEOUT)
                else -> throw GatewayError(ErrorCode.E_BLOCKED, "确认状态无效，拒绝执行危险操作：$tool", "overlay", fallback = "按站规收尾，不要换路重试同一危险动作")
            }

            if (SafetyPolicy.fingerprint(args) != initFp) stale("确认后工具参数已变化")
            afterConfirmationAllowed(tool, deepCopy(frozen), initCtx)

            val waitBudget = if (cfg.disableForegroundWait()) 0L else cfg.timing.foregroundWaitBudgetMs(dec.riskTier)
            var waited = false
            if (waitBudget > 0L) {
                val start = cfg.clock()
                while (true) {
                    if (store.expire()) stale("语义意图已过期，放弃前台恢复等待")
                    if (cfg.currentForegroundPackage() == intent.targetPackage) break
                    val now = cfg.clock()
                    if (!withinIntentWindow(start, now, waitBudget)) stale("等待目标应用回到前台超时（${waitBudget / 1000}s）")
                    waited = true
                    cfg.sleep(minOf(cfg.foregroundPollIntervalMs, (waitBudget - (now - start).coerceAtLeast(0L)).coerceAtLeast(1L)))
                }
                if (waited) cfg.onAuditNote("intent_wait=recovered")
            }

            val approved = store.consume(intent.intentId) ?: stale("语义意图已过期或已消费")
            val nowBefore = cfg.clock()
            val expired = nowBefore >= initInput.expiresAtMs || nowBefore >= initPrep.expiresAtMs
            fun rebuild() = when (val r = deps.rebuildEvidence(approved)) {
                is EvidenceRebuild.Rebuilt -> {
                    if (!cfg.installRebuiltEvidence(approved, r)) stale("重建证据通过但无法为当前焦点安装有效证据")
                    cfg.onAuditNote("intent_evidence=rebuilt")
                }
                is EvidenceRebuild.Mismatch -> stale("执行前证据重建不匹配：${r.reason}")
                is EvidenceRebuild.Unverified -> stale("执行前证据重建无法验证：${r.reason}")
            }

            if (waited || expired) rebuild()
            var cur = readContextOrStale(frozen)
            if (!waited && !expired && deps.timing.requiresEvidenceRebuild(dec.riskTier) &&
                (cur.target?.inputCommitEvidence == null || cur.target?.preparedTargetEvidence == null)
            ) { rebuild(); cur = readContextOrStale(frozen) }

            requireKnownForeground(tool, level, cur)
            val nowExec = cfg.clock()
            if (!IntentMatchPolicy.isIntentLive(approved, nowExec, cfg.timing.intentTtlMs)) stale("语义意图已超过有效期")
            validateExecChain(tool, frozen, initCtx, cur)
            when (val m = IntentMatchPolicy.matches(approved, cur, nowExec, requiresTargetSession = true)) {
                IntentMatch.Matched -> cfg.onAuditNote("intent_match=matched")
                is IntentMatch.Rejected -> stale("执行前语义意图不匹配：${m.reason}")
            }
            cur
        } finally { store.discard(intent.intentId) }
    }

    private fun buildIntent(tool: String, dec: SafetyDecision.ConfirmationRequired, ctx: SafetyContext, id: String, createdAt: Long): ApprovalIntent? {
        val enter = tool == "press_key" && dec.action.equals("enter", ignoreCase = true)
        if (!enter && !(tool == "ui_action" && dec.riskTier == RiskTier.RETRACTABLE)) return null
        val t = ctx.target ?: return null
        val input = t.inputCommitEvidence ?: return null
        val prep = t.preparedTargetEvidence?.takeIf { it.label.isNotBlank() && it.packageName == ctx.packageName } ?: return null
        return ApprovalIntent(id, dec.riskTier, if (enter) "发送消息" else "${dec.action}消息", ctx.packageName, prep.label, input.sha256, input.length, input.preview, createdAt, null, input.ocrBaseline)
    }

    private fun validateExecChain(tool: String, args: JSONObject, init: SafetyContext, cur: SafetyContext) {
        if (init.packageName != cur.packageName) stale("确认后前台 App 已变化")
        if (init.sameAppMultiWindow != cur.sameAppMultiWindow) stale("确认后多窗口形态已变化")
        val t = cur.target ?: stale("执行前未解析到目标上下文")
        val id = t.focusIdentity ?: stale("执行前解析不到焦点输入身份")
        if (cur.sameAppMultiWindow && (id.source == IdentitySource.IME_ONLY || t.focusedInputBounds == null || t.windowPane.isNullOrBlank())) stale("同应用多窗口下执行前缺少输入框几何或窗格归属")
        if (!FocusIdentity.boundsConsistent(id.source, t.focusedInputBounds)) stale("执行前焦点几何与身份来源不一致：${id.describe()} bounds=${t.focusedInputBounds ?: "-"}")
        val input = t.inputCommitEvidence ?: stale("执行前短时输入提交证据已过期")
        if (input.identity != id) stale("执行前输入提交证据与焦点身份不一致")
        if (id.degraded && !input.readbackVerified) stale("执行前降级链缺少 OCR 落框读回验证")
        val prep = t.preparedTargetEvidence ?: stale("执行前短时目标会话证据已过期")
        if (prep.label.isBlank() || prep.packageName != cur.packageName || prep.identity != id || prep.bounds != t.focusedInputBounds) stale("执行前短时目标会话证据与当前焦点不匹配")
        if (tool == "ui_action") {
            val b = init.target ?: stale("确认前未解析到 UI 目标")
            if (t.ref.isNullOrBlank() || t.bounds.isBlank()) stale("执行前 UI 目标已失效")
            if (b.text != t.text || b.description != t.description || b.windowPane != t.windowPane) stale("执行前 UI 目标控件证据已变化")
        } else if (tool == "press_key" && args.optString("key").equals("enter", ignoreCase = true) && init.target?.windowPane != t.windowPane) {
            stale("确认后目标窗口位置已变化")
        }
    }

    private fun validateStrict(tool: String, args: JSONObject, init: SafetyContext, cur: SafetyContext) {
        if (init.packageName != cur.packageName || init.activityName != cur.activityName) stale("确认后前台 App/Activity 已变化")
        if (init.identityBootstrapped != cur.identityBootstrapped) stale("确认后前台身份来源已变化（自举包级身份 ↔ 窗口事件身份）")
        if (init.sameAppMultiWindow != cur.sameAppMultiWindow) stale("确认后多窗口形态已变化")
        when {
            tool == "ui_action" -> {
                val b = init.target ?: stale("确认前未解析到 UI 目标"); val a = cur.target ?: stale("确认后 UI 目标已失效")
                if (b.bounds != a.bounds) stale("确认后 UI 目标边框已变化：${b.bounds} → ${a.bounds}")
                if (b.ref != a.ref || b.text != a.text || b.description != a.description || b.source != a.source || b.windowPane != a.windowPane) stale("确认后 UI 目标证据已变化")
            }
            tool == "press_key" && args.optString("key").equals("enter", ignoreCase = true) -> {
                if (init.target?.windowPane != cur.target?.windowPane) stale("确认后目标窗口位置已变化")
                val b = init.target?.focusIdentity ?: stale("确认前未解析到焦点输入身份")
                val a = cur.target?.focusIdentity ?: stale("确认后解析不到焦点输入身份（确认前为 ${b.describe()}）")
                if (b != a) stale("确认后焦点输入身份已变化：${b.describe()} → ${a.describe()}")
                val bb = init.target.focusedInputBounds; val ab = cur.target.focusedInputBounds
                if (!FocusIdentity.boundsConsistent(b.source, bb)) stale("确认前焦点几何与身份来源不一致：${b.describe()} bounds=${bb ?: "-"}")
                if (!FocusIdentity.boundsConsistent(a.source, ab)) stale("确认后焦点几何与身份来源不一致：${a.describe()} bounds=${ab ?: "-"}")
                if (bb != ab) stale("确认后焦点输入框位置已变化：${bb ?: "-"} → ${ab ?: "-"}")
                val bi = init.target.inputCommitEvidence ?: stale("确认前没有短时输入提交证据")
                val ai = cur.target.inputCommitEvidence ?: stale("确认后短时输入提交证据已过期")
                if (bi != ai) stale("确认后短时输入提交证据已变化")
                val bt = init.target.preparedTargetEvidence; val at = cur.target.preparedTargetEvidence
                if (bt != null && at == null) stale("确认后短时目标会话证据已过期")
                if (bt != at) stale("确认后短时目标会话证据已变化")
            }
        }
    }

    private fun readContextOrStale(frozen: JSONObject) = try { contextProvider(deepCopy(frozen)) } catch (e: Throwable) { stale("确认后无法重新获取目标上下文：${e.message.orEmpty()}") }
    private fun requireKnownForeground(tool: String, level: Level, ctx: SafetyContext) {
        if (level != Level.R && !ctx.foregroundKnown) throw GatewayError(ErrorCode.E_BLOCKED, "前台 APPLICATION 身份未知，拒绝执行 $level 级工具：$tool", "safety", fallback = "等待有效的 APPLICATION 前台窗口事件后重新感知并重试")
    }
    private fun deniedError(tool: String) = GatewayError(ErrorCode.E_BLOCKED, "用户拒绝了危险操作：$tool", "overlay", fallback = "按站规收尾，不要换路重试同一危险动作")
    private fun stale(msg: String): Nothing = throw GatewayError(ErrorCode.E_STALE_REF, msg, "safety", fallback = "重新感知当前页面和目标后再发起一次新调用")
    private fun deepCopy(args: JSONObject) = JSONObject(args.toString())
}
