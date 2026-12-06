package dev.magina.gateway.core

import org.json.JSONObject
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

enum class IdentitySource { A11Y, IME_CURSOR_ANCHOR, IME_ONLY }

/** 焦点输入身份：a11y 节点 id、IME 光标锚点窗口与 IME 会话身份显式分层，禁止隐式降级。 */
data class FocusIdentity(
    val source: IdentitySource,
    val a11yInputId: String?,
    val imeSessionId: String,
    val cursorAnchorWindowId: Int? = null,
) {
    init {
        require(isImeSessionId(imeSessionId)) { "imeSessionId 必须是 IME producer 格式" }
        when (source) {
            IdentitySource.A11Y -> require(isA11yNodeId(a11yInputId) && cursorAnchorWindowId == null) { "A11Y 身份必须携带节点 id 且无锚点窗口" }
            IdentitySource.IME_CURSOR_ANCHOR -> require(a11yInputId == null && cursorAnchorWindowId != null && cursorAnchorWindowId >= 0) { "IME 光标锚点身份必须携带非负窗口 id 且无 a11y id" }
            IdentitySource.IME_ONLY -> require(a11yInputId == null && cursorAnchorWindowId == null) { "IME-only 身份不得携带 a11y id 或锚点窗口" }
        }
    }

    val degraded: Boolean get() = source != IdentitySource.A11Y
    fun describe() = "source=${source.name.lowercase()},a11y=${a11yInputId ?: "-"},ime=$imeSessionId" + cursorAnchorWindowId?.let { ",win=$it" }.orEmpty()

    companion object {
        private val IME_SESSION_PATTERN = Regex("^ime\\|[0-9a-f]{24}$")
        fun isImeSessionId(value: String?) = value != null && value.matches(IME_SESSION_PATTERN)
        fun isA11yNodeId(value: String?) = !value.isNullOrBlank() && value.count { it == '|' } == 4
        fun of(a11yInputId: String?, imeSessionId: String?): FocusIdentity? = if (!isImeSessionId(imeSessionId)) null else when {
            isA11yNodeId(a11yInputId) -> FocusIdentity(IdentitySource.A11Y, a11yInputId, imeSessionId!!)
            a11yInputId.isNullOrBlank() -> FocusIdentity(IdentitySource.IME_ONLY, null, imeSessionId!!)
            else -> null
        }
        fun ofCursorAnchor(windowId: Int, imeSessionId: String?): FocusIdentity? =
            if (windowId < 0 || !isImeSessionId(imeSessionId)) null else FocusIdentity(IdentitySource.IME_CURSOR_ANCHOR, null, imeSessionId!!, windowId)
        fun boundsConsistent(source: IdentitySource, bounds: String?) =
            if (source == IdentitySource.IME_ONLY) bounds == null else !bounds.isNullOrBlank()
    }
}

data class InputCommitEvidence(
    val commitId: Long, val preview: String, val length: Int, val sha256: String,
    val identity: FocusIdentity, val readbackVerified: Boolean,
    val committedAtMs: Long, val expiresAtMs: Long, val ocrBaseline: IntentOcrBaseline? = null,
) {
    fun matchesReadableText(text: String) = length == text.length && sha256 == sha256(text) && preview == preview(text)
    override fun toString() = "InputCommitEvidence(commitId=$commitId, length=$length, readbackVerified=$readbackVerified)"
    companion object {
        const val PREVIEW_LIMIT = 64
        fun sha256(text: String) = sha256Hex(text)
        internal fun preview(text: String) = if (text.length <= PREVIEW_LIMIT) text else text.take(PREVIEW_LIMIT) + "…"
    }
}

class InputCommitEvidenceStore(
    private val ttlMs: Long = DEFAULT_TTL_MS,
    private val clock: () -> Long = { System.nanoTime() / 1_000_000L },
) {
    private val seq = AtomicLong()
    @Volatile private var latest: InputCommitEvidence? = null
    init { require(ttlMs > 0) { "ttlMs 必须大于 0" } }

    @Synchronized fun record(text: String, identity: FocusIdentity, readbackVerified: Boolean): InputCommitEvidence {
        val now = clock()
        return InputCommitEvidence(seq.incrementAndGet(), InputCommitEvidence.preview(text), text.length, InputCommitEvidence.sha256(text), identity, readbackVerified, now, now + ttlMs, IntentOcrBaseline.fromContent(text)).also { latest = it }
    }

    @Synchronized fun installRebuilt(rebuilt: EvidenceRebuild.Rebuilt, preview: String, ocrBaseline: IntentOcrBaseline?, identity: FocusIdentity, readbackVerified: Boolean): InputCommitEvidence {
        val now = clock()
        return InputCommitEvidence(seq.incrementAndGet(), preview, rebuilt.length, rebuilt.sha256, identity, readbackVerified, now, now + ttlMs, ocrBaseline).also { latest = it }
    }

    @Synchronized fun current(identity: FocusIdentity?, readableText: String? = null): InputCommitEvidence? {
        val e = latest ?: return null
        if (clock() >= e.expiresAtMs) { latest = null; return null }
        if (identity == null || e.identity != identity) return null
        if (readableText != null && !e.matchesReadableText(readableText)) return null
        return e
    }

    @Synchronized fun clear() { latest = null }
    companion object { const val DEFAULT_TTL_MS = 120_000L }
}

data class PreparedTargetEvidence(
    val preparedId: Long, val label: String, val packageName: String,
    val identity: FocusIdentity, val bounds: String?, val preparedAtMs: Long, val expiresAtMs: Long,
)

class PreparedTargetEvidenceStore(
    private val ttlMs: Long = DEFAULT_TTL_MS,
    private val clock: () -> Long = { System.nanoTime() / 1_000_000L },
) {
    private val seq = AtomicLong()
    @Volatile private var latest: PreparedTargetEvidence? = null
    init { require(ttlMs > 0) { "ttlMs 必须大于 0" } }

    @Synchronized fun record(label: String, packageName: String, identity: FocusIdentity, bounds: String?): PreparedTargetEvidence {
        require(label.isNotBlank() && packageName.isNotBlank()) { "label 与 packageName 不能为空" }
        require(FocusIdentity.boundsConsistent(identity.source, bounds)) { "bounds 必须与身份来源一致地存在或缺失" }
        val now = clock()
        return PreparedTargetEvidence(seq.incrementAndGet(), label, packageName, identity, bounds, now, now + ttlMs).also { latest = it }
    }

    @Synchronized fun installRebuilt(rebuilt: EvidenceRebuild.Rebuilt, identity: FocusIdentity, bounds: String?) =
        record(rebuilt.targetLabel, rebuilt.packageName, identity, bounds)

    @Synchronized fun current(packageName: String?, identity: FocusIdentity?, bounds: String?): PreparedTargetEvidence? {
        val e = latest ?: return null
        if (clock() >= e.expiresAtMs || packageName.isNullOrBlank() || e.packageName != packageName ||
            identity == null || e.identity != identity || !FocusIdentity.boundsConsistent(identity.source, bounds) || e.bounds != bounds
        ) { latest = null; return null }
        return e
    }

    @Synchronized fun peekActive(): PreparedTargetEvidence? = latest?.takeIf { clock() < it.expiresAtMs } ?: run { latest = null; null }
    @Synchronized fun clear() { latest = null }
    companion object { const val DEFAULT_TTL_MS = 120_000L }
}

internal fun guardPreparedTargetTypeTextArgs(args: JSONObject, preparedStore: PreparedTargetEvidenceStore, inputStore: InputCommitEvidenceStore) {
    if (preparedStore.peekActive() == null || !args.has("ref")) return
    preparedStore.clear(); inputStore.clear()
    throw GatewayError(ErrorCode.E_BLOCKED, "已准备目标的 type_text 只允许写当前焦点，禁止同时提供 ref", "safety", false, "重新运行目标准备宏后，使用不含 ref 的 type_text")
}

class UiMutationCoordinator {
    private val lock = ReentrantLock(true)
    fun <T> runExclusive(block: () -> T): T = lock.withLock(block)
}

internal fun shouldSerializeUiCall(level: Level?, toolName: String, scrollSearch: Boolean) =
    level != null && (level != Level.R || (toolName == "ui_find" && scrollSearch))

private fun isPreservedSendOrEnter(tool: String, key: String?, action: String?, isSend: Boolean) =
    (tool == "press_key" && key.equals("enter", ignoreCase = true)) || (isSend && tool == "ui_action" && action in setOf("click", "long_click"))

internal fun invalidateInputEvidenceForMutation(
    store: InputCommitEvidenceStore, level: Level?, toolName: String, key: String? = null,
    action: String? = null, scrollSearch: Boolean = false, isRetractableSendAction: Boolean = false,
) = (shouldSerializeUiCall(level, toolName, scrollSearch) && !isPreservedSendOrEnter(toolName, key, action, isRetractableSendAction)).also { if (it) store.clear() }

internal fun invalidatePreparedTargetForMutation(
    store: PreparedTargetEvidenceStore, level: Level?, toolName: String, key: String? = null,
    scrollSearch: Boolean = false, action: String? = null, isRetractableSendAction: Boolean = false,
) = (shouldSerializeUiCall(level, toolName, scrollSearch) && toolName != "type_text" && !isPreservedSendOrEnter(toolName, key, action, isRetractableSendAction)).also { if (it) store.clear() }

internal fun preparedTargetSurvivesTypeText(before: PreparedTargetEvidence?, after: PreparedTargetEvidence?, input: InputCommitEvidence?, succeeded: Boolean) =
    succeeded && before != null && before == after && input != null && input.identity == after.identity

enum class SendVerification { SENT, NOT_SENT, UNVERIFIED }
data class SendVerdict(val state: SendVerification, val channel: String, val detail: String)

object SendVerdictPolicy {
    const val MIN_PROBE_CHARS = 4

    fun fromAccessibilityText(committed: InputCommitEvidence?, text: String) = when {
        committed == null -> SendVerdict(SendVerification.UNVERIFIED, "a11y", "没有已提交文本证据可作基线")
        text.isBlank() -> SendVerdict(SendVerification.SENT, "a11y", "输入框已清空")
        committed.matchesReadableText(text) -> SendVerdict(SendVerification.NOT_SENT, "a11y", "输入框仍逐字保留已提交内容")
        else -> SendVerdict(SendVerification.UNVERIFIED, "a11y", "输入框内容既非空也不等于已提交内容（长度=${text.length}）")
    }

    fun fromOcrReadback(committed: InputCommitEvidence?, readback: String?, normalize: (String) -> String): SendVerdict {
        if (committed == null) return SendVerdict(SendVerification.UNVERIFIED, "ocr", "没有已提交文本证据可作基线")
        if (committed.length > InputCommitEvidence.PREVIEW_LIMIT) return SendVerdict(SendVerification.UNVERIFIED, "ocr", "已提交文本 ${committed.length} 字超过预览上限 ${InputCommitEvidence.PREVIEW_LIMIT}，证据里只有截断前缀，OCR 腿无法据此判定")
        val wanted = normalize(committed.preview)
        if (wanted.length < MIN_PROBE_CHARS) return SendVerdict(SendVerification.UNVERIFIED, "ocr", "归一后的基线只有 ${wanted.length} 字，不足 $MIN_PROBE_CHARS 字")
        val actual = normalize(readback.orEmpty())
        return when {
            actual.isBlank() -> SendVerdict(SendVerification.UNVERIFIED, "ocr", "输入栏区域一个字都没读到：分不清是内容已消失还是这一轮读回失败")
            actual.contains(wanted) -> SendVerdict(SendVerification.NOT_SENT, "ocr", "输入栏仍显示已提交内容")
            else -> SendVerdict(SendVerification.SENT, "ocr", "输入栏读到了其它文字但已不含已提交内容")
        }
    }
}
