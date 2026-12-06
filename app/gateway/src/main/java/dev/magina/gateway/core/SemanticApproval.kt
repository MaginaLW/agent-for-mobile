package dev.magina.gateway.core

enum class ApprovalChannel(val wireName: String) { OVERLAY("overlay"), NOTIFICATION("notification") }

class ApprovalChannelRecorder(private val complete: (Boolean) -> Boolean) {
    @Volatile private var winner: ApprovalChannel? = null
    private val lock = Any()
    fun decide(channel: ApprovalChannel, allowed: Boolean) = synchronized(lock) { complete(allowed).also { if (it && winner == null) winner = channel } }
    fun winner(): ApprovalChannel? = winner
}

enum class ApprovalOutcome { ACCEPTED, NO_PENDING, ID_MISMATCH, NONCE_MISMATCH, ALREADY_DECIDED }

/** 危险动作审批通知回执裁决点：验证确认编号与 128-bit 一次性 nonce，先到者赢。 */
object ConfirmApprovalArbiter {
    private class Pending(val confirmationId: String, val nonce: String, val complete: (Boolean) -> Boolean) { var decided = false }
    @Volatile private var pending: Pending? = null
    val isPending: Boolean get() = pending?.decided == false
    fun newNonce(): String = randomHex128()

    @Synchronized fun open(confirmationId: String, nonce: String, complete: (Boolean) -> Boolean) {
        require(confirmationId.isNotBlank()) { "confirmationId 不能为空" }
        require(nonce.isNotBlank()) { "nonce 不能为空" }
        pending = Pending(confirmationId, nonce, complete)
    }
    @Synchronized fun close(confirmationId: String) { if (pending?.confirmationId == confirmationId) pending = null }
    @Synchronized fun decide(confirmationId: String, nonce: String, allowed: Boolean): ApprovalOutcome {
        val cur = pending ?: return ApprovalOutcome.NO_PENDING
        if (cur.confirmationId != confirmationId) return ApprovalOutcome.ID_MISMATCH
        if (!constantTimeEquals(cur.nonce, nonce)) return ApprovalOutcome.NONCE_MISMATCH
        if (cur.decided) return ApprovalOutcome.ALREADY_DECIDED
        cur.decided = true
        return if (cur.complete(allowed)) ApprovalOutcome.ACCEPTED else ApprovalOutcome.ALREADY_DECIDED
    }
    @Synchronized fun resetForTest() { pending = null }
}

/** 通知栏与确认卡三层文案：锁屏 publicLine 绝不含明文预览。 */
object ConfirmNotificationContent {
    const val TITLE = "⚠ Agent 请求执行危险操作"
    private val RETRACT_WINDOWS = mapOf("com.tencent.mm" to "微信约 2 分钟")
    fun tierLabel(tier: RiskTier) = if (tier == RiskTier.IRREVERSIBLE) "不可逆" else "可撤回"
    fun publicLine(tier: RiskTier, action: String, target: String) = "${tierLabel(tier)} · ${action.ifBlank { "危险动作" }} → ${target.ifBlank { "未知目标" }}"
    fun expandedText(tier: RiskTier, target: String, preview: String?) = buildString {
        append("风险档位：").append(tierDetail(tier))
        append("\n目标会话：").append(target.ifBlank { "不可识别" })
        append("\n实际输入预览：").append(when { preview == null -> "（本次动作没有输入内容）"; preview.isBlank() -> "（空）"; else -> preview })
    }
    fun tierDetail(tier: RiskTier, targetPackage: String = "") = when (tier) {
        RiskTier.IRREVERSIBLE -> "I 级 · 不可撤销（做完之后你没有自救手段）"
        RiskTier.RETRACTABLE -> RETRACT_WINDOWS[targetPackage]?.let { "II 级 · 有撤回窗口（$it）" } ?: "II 级 · 有撤回窗口（时长以该 App 规则为准）"
    }
    fun tierEvidenceLine(tier: RiskTier, targetPackage: String = "") = "风险档位：" + tierDetail(tier, targetPackage)
}

/** 危险路径终态 fallback 措辞（与站规 §4 对齐：禁止输出 [AWAIT_CONFIRM] 或重试）。 */
object SafetyFallbacks {
    const val TERMINAL = "按站规报告「结果：失败」；不得输出 [AWAIT_CONFIRM]，不得重试同一危险动作，也不得换路达到相同副作用"
    const val CONFIRM_TIMEOUT = "$TERMINAL。并写明：确认窗口内无人决定，本次危险动作未执行"
    const val OVERLAY_PERMISSION_MISSING = "$TERMINAL。并写明：网关缺少悬浮窗权限，需用户在系统设置中授予后重跑"
    const val OVERLAY_CHANNEL_DOWN = "$TERMINAL。并写明确认通道不可用的具体表现，供人排查"
    const val OVERLAY_LOCKED = "$TERMINAL。并写明：设备处于锁屏或息屏状态，禁止在锁屏上展示确认卡，本次危险动作未执行"
}

data class ApprovalIntent(
    val intentId: String, val riskTier: RiskTier, val actionKind: String,
    val targetPackage: String, val targetLabel: String, val contentSha256: String,
    val contentLength: Int, val preview: String, val createdAtMs: Long,
    val approvedAtMs: Long? = null, val ocrBaseline: IntentOcrBaseline? = null,
) {
    val contentNormalized: String? get() = ocrBaseline?.normalized
    override fun toString() = "ApprovalIntent(riskTier=$riskTier, contentLength=$contentLength, approved=${approvedAtMs != null})"
}

class IntentOcrBaseline private constructor(val normalized: String, val sha256: String, val length: Int) {
    override fun toString() = "IntentOcrBaseline(length=$length)"
    companion object {
        fun fromContent(content: String) = IntentOcrBaseline(TextNorm.ocr(content), InputCommitEvidence.sha256(content), content.length)
    }
}

sealed interface IntentMatch {
    data object Matched : IntentMatch
    data class Rejected(val reason: String) : IntentMatch
}

object IntentMatchPolicy {
    fun matches(intent: ApprovalIntent, context: SafetyContext, nowMs: Long, requiresTargetSession: Boolean): IntentMatch {
        if (context.packageName != intent.targetPackage) return IntentMatch.Rejected("前台包与批准的意图不符：${intent.targetPackage} → ${context.packageName}")
        val input = context.target?.inputCommitEvidence ?: return IntentMatch.Rejected("执行前没有短时输入提交证据")
        if (input.sha256 != intent.contentSha256 || input.length != intent.contentLength) return IntentMatch.Rejected("内容与批准的不一致：长度 ${intent.contentLength} → ${input.length}")
        if (nowMs >= input.expiresAtMs) return IntentMatch.Rejected("短时输入提交证据已过期")
        if (requiresTargetSession) {
            val prep = context.target?.preparedTargetEvidence ?: return IntentMatch.Rejected("执行前没有短时目标会话证据")
            if (prep.label != intent.targetLabel) return IntentMatch.Rejected("目标会话与批准的不符：${intent.targetLabel} → ${prep.label}")
            if (prep.packageName != intent.targetPackage) return IntentMatch.Rejected("目标会话证据的包与意图不符")
            if (nowMs >= prep.expiresAtMs) return IntentMatch.Rejected("短时目标会话证据已过期")
        }
        return IntentMatch.Matched
    }

    fun isIntentLive(intent: ApprovalIntent, nowMs: Long, intentTtlMs: Long): Boolean {
        val approvedAt = intent.approvedAtMs ?: return false
        return approvedAt >= intent.createdAtMs && withinIntentWindow(approvedAt, nowMs, intentTtlMs)
    }
}

internal fun withinIntentWindow(startMs: Long, nowMs: Long, budgetMs: Long): Boolean {
    if (budgetMs <= 0 || nowMs < startMs) return false
    val elapsed = nowMs - startMs
    return elapsed >= 0 && elapsed < budgetMs
}

enum class IntentApprovalOutcome { APPROVED, DENIED, ALREADY_DECIDED, ID_MISMATCH, NONCE_MISMATCH, EXPIRED, NO_PENDING }

class IntentApprovalStore(
    intent: ApprovalIntent, confirmationId: String, nonce: String,
    private val timing: IntentApprovalTiming = IntentApprovalTiming(),
    private val clock: () -> Long = { System.nanoTime() / 1_000_000L },
) {
    private data class Entry(val intent: ApprovalIntent, val confirmationId: String, val nonce: String)
    private var pending: Entry? = Entry(intent, confirmationId, nonce)
    private var lastObservedAtMs = intent.createdAtMs

    init {
        require(intent.intentId.isNotBlank() && confirmationId.isNotBlank() && nonce.isNotBlank()) { "审批标识与 nonce 不能为空" }
        require(intent.approvedAtMs == null) { "意图仓只接受尚未获批的意图" }
    }

    @get:Synchronized val isPending: Boolean get() = pending != null

    @Synchronized fun decide(confirmationId: String, nonce: String, allowed: Boolean): IntentApprovalOutcome {
        val cur = pending ?: return IntentApprovalOutcome.NO_PENDING
        if (cur.confirmationId != confirmationId) return IntentApprovalOutcome.ID_MISMATCH
        if (!constantTimeEquals(cur.nonce, nonce)) return IntentApprovalOutcome.NONCE_MISMATCH
        val now = readTime() ?: return IntentApprovalOutcome.EXPIRED
        if (!isCurrentAt(cur, now)) { pending = null; return IntentApprovalOutcome.EXPIRED }
        if (cur.intent.approvedAtMs != null) return IntentApprovalOutcome.ALREADY_DECIDED
        if (!allowed) { pending = null; return IntentApprovalOutcome.DENIED }
        pending = cur.copy(intent = cur.intent.copy(approvedAtMs = now))
        return IntentApprovalOutcome.APPROVED
    }

    @Synchronized fun consume(intentId: String): ApprovalIntent? {
        val cur = pending ?: return null
        if (cur.intent.intentId != intentId) return null
        pending = null
        val now = readTime() ?: return null
        return cur.intent.takeIf { IntentMatchPolicy.isIntentLive(it, now, timing.intentTtlMs) }
    }

    @Synchronized fun expire(): Boolean {
        val cur = pending ?: return false
        val now = readTime() ?: return true
        return if (isCurrentAt(cur, now)) false else { pending = null; true }
    }

    @Synchronized fun discard(intentId: String) = if (pending?.intent?.intentId == intentId) { pending = null; true } else false

    private fun isCurrentAt(e: Entry, now: Long) =
        if (e.intent.approvedAtMs == null) withinIntentWindow(e.intent.createdAtMs, now, timing.decisionTimeoutMs)
        else IntentMatchPolicy.isIntentLive(e.intent, now, timing.intentTtlMs)

    private fun readTime(): Long? {
        val now = try { clock() } catch (e: Exception) { pending = null; throw e }
        if (now < lastObservedAtMs) { pending = null; return null }
        lastObservedAtMs = now
        return now
    }
}

data class IntentApprovalTiming(
    val decisionTimeoutMs: Long = 90_000L,
    val intentTtlMs: Long = 360_000L,
    val retractableForegroundWaitBudgetMs: Long = 300_000L,
) {
    init {
        require(decisionTimeoutMs > 0 && intentTtlMs > 0 && retractableForegroundWaitBudgetMs >= 0) { "意图时钟参数非法" }
        require(intentTtlMs >= retractableForegroundWaitBudgetMs) { "意图有效期必须覆盖前台等待预算" }
    }
    fun foregroundWaitBudgetMs(riskTier: RiskTier) = if (riskTier == RiskTier.RETRACTABLE) retractableForegroundWaitBudgetMs else 0L
    fun requiresEvidenceRebuild(riskTier: RiskTier): Boolean {
        val ttl = minOf(InputCommitEvidenceStore.DEFAULT_TTL_MS, PreparedTargetEvidenceStore.DEFAULT_TTL_MS)
        return decisionTimeoutMs >= ttl || foregroundWaitBudgetMs(riskTier) >= ttl - decisionTimeoutMs
    }
}

class IntentApprovalDependencies(
    val riskTier: RiskTier,
    val timing: IntentApprovalTiming = IntentApprovalTiming(),
    private val evidenceReader: IntentEvidenceReader? = null,
) {
    init { require(!timing.requiresEvidenceRebuild(riskTier) || evidenceReader != null) { "等待可能到达证据 TTL，必须实际装配目标与内容读回通道" } }
    fun rebuildEvidence(intent: ApprovalIntent): EvidenceRebuild {
        if (intent.riskTier != riskTier) return EvidenceRebuild.Unverified("意图档位与装配档位不符")
        val reader = evidenceReader ?: return EvidenceRebuild.Unverified("未装配目标与内容读回通道")
        val readback = try { reader.read() } catch (_: Exception) { return EvidenceRebuild.Unverified("目标或内容读回通道失败") }
        return EvidenceRebuildPolicy.judge(intent, readback)
    }
}

enum class IntentReadbackChannel { A11Y, OCR }

data class IntentEvidenceReadback(
    val packageName: String?, val targetLabel: String?, val content: String?,
    val targetChannel: IntentReadbackChannel, val contentChannel: IntentReadbackChannel,
) {
    override fun toString() = "IntentEvidenceReadback(targetChannel=$targetChannel, contentChannel=$contentChannel)"
}

fun interface IntentEvidenceReader { fun read(): IntentEvidenceReadback }

sealed interface EvidenceRebuild {
    data class Rebuilt(val packageName: String, val targetLabel: String, val sha256: String, val length: Int) : EvidenceRebuild
    data class Mismatch(val reason: String) : EvidenceRebuild
    data class Unverified(val reason: String) : EvidenceRebuild
}

object EvidenceRebuildPolicy {
    const val OCR_EXTRA_TOLERANCE = 4

    fun judge(intent: ApprovalIntent, readback: IntentEvidenceReadback): EvidenceRebuild {
        val approvedAt = intent.approvedAtMs ?: return EvidenceRebuild.Unverified("意图尚未获批")
        if (approvedAt < intent.createdAtMs) return EvidenceRebuild.Unverified("意图批准时间早于请求创建")
        if (readback.packageName.isNullOrBlank()) return EvidenceRebuild.Unverified("目标包读不回来")
        if (readback.packageName != intent.targetPackage) return EvidenceRebuild.Mismatch("目标包与批准的不符")
        if (readback.targetLabel.isNullOrBlank()) return EvidenceRebuild.Unverified("目标会话读不回来")
        when (readback.targetChannel) {
            IntentReadbackChannel.A11Y -> if (readback.targetLabel != intent.targetLabel) return EvidenceRebuild.Unverified("标题读回与已批准会话对不上，无法确认目标会话")
            IntentReadbackChannel.OCR -> when (LabelMatchPolicy.verdict(intent.targetLabel, readback.targetLabel)) {
                LabelMatchPolicy.Verdict.MATCH -> Unit
                LabelMatchPolicy.Verdict.PARTIAL -> return EvidenceRebuild.Unverified("会话标题像漏识，无法确认目标会话")
                LabelMatchPolicy.Verdict.DIFFERENT -> return EvidenceRebuild.Unverified("会话标题归一后不精确相同，无法确认目标会话")
            }
        }
        val content = readback.content
        if (content.isNullOrEmpty()) return EvidenceRebuild.Unverified("输入内容读不回来")
        if (readback.contentChannel == IntentReadbackChannel.OCR) {
            val base = intent.ocrBaseline ?: return EvidenceRebuild.Unverified("意图缺少 OCR 归一全文基线")
            if (base.sha256 != intent.contentSha256 || base.length != intent.contentLength) return EvidenceRebuild.Unverified("意图缺少一致的 OCR 归一全文基线与内容摘要")
            if (base.normalized.isEmpty()) return EvidenceRebuild.Unverified("批准内容归一后为空，无法比对 OCR")
            val got = TextNorm.ocr(content)
            if (got.isEmpty()) return EvidenceRebuild.Unverified("OCR 输入内容归一后为空")
            val extra = got.length - base.normalized.length
            if (extra > OCR_EXTRA_TOLERANCE) return EvidenceRebuild.Mismatch("OCR 内容多出 $extra 字，超过 $OCR_EXTRA_TOLERANCE 字噪声容差")
            if (!got.contains(base.normalized)) return EvidenceRebuild.Unverified("OCR 内容与批准基线不匹配，可能漏识，读不准不敢放行")
            return EvidenceRebuild.Rebuilt(intent.targetPackage, intent.targetLabel, intent.contentSha256, intent.contentLength)
        }
        val sha = InputCommitEvidence.sha256(content)
        if (sha != intent.contentSha256 || content.length != intent.contentLength) return EvidenceRebuild.Mismatch("输入内容摘要或长度与批准的不符")
        return EvidenceRebuild.Rebuilt(intent.targetPackage, intent.targetLabel, sha, content.length)
    }
}
