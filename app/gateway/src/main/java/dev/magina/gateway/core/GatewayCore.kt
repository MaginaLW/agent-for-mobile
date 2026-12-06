package dev.magina.gateway.core

import android.os.SystemClock
import org.json.JSONObject
import java.security.MessageDigest
import java.security.SecureRandom

/** 动作分级：R 只读 / W 普通写 / D 危险。 */
enum class Level { R, W, D }

/** 封闭错误码集（spec §4）。 */
enum class ErrorCode {
    E_PERM_MISSING, E_CHANNEL_DOWN, E_UNSUPPORTED_KEY, E_NOT_FOUND, E_AMBIGUOUS,
    E_STALE_REF, E_TIMEOUT, E_VERIFY_FAIL, E_BLOCKED, E_CONFIRM_REQUIRED,
    E_CONFIRM_TIMEOUT, E_RETRY_EXHAUSTED, E_LOW_CONFIDENCE, E_RATE_LIMITED,
    E_INVALID_ARG, E_INTERNAL
}

class GatewayError(
    val code: ErrorCode,
    message: String,
    val channel: String = "",
    val retryable: Boolean = false,
    val fallback: String = "",
    val extra: JSONObject? = null,
) : Exception(message)

/** 统一响应信封：{ok, data|error, ctx, audit_id}。 */
object Envelope {
    fun ok(data: JSONObject, ctx: JSONObject, auditId: String): JSONObject = JSONObject()
        .put("ok", true).put("data", data).put("ctx", ctx).put("audit_id", auditId)

    fun err(e: GatewayError, ctx: JSONObject, auditId: String): JSONObject {
        val err = JSONObject()
            .put("code", e.code.name)
            .put("message", e.message ?: "")
            .put("channel", e.channel)
            .put("retryable", e.retryable)
            .put("fallback", e.fallback)
        e.extra?.let { err.put("extra", it) }
        return JSONObject().put("ok", false).put("error", err).put("ctx", ctx).put("audit_id", auditId)
    }
}

private val coreRandom = SecureRandom()

internal fun randomHex128(): String = ByteArray(16).also(coreRandom::nextBytes).joinToString("") { "%02x".format(it) }

internal fun sha256Hex(text: String): String = MessageDigest.getInstance("SHA-256")
    .digest(text.toByteArray(Charsets.UTF_8))
    .joinToString("") { "%02x".format(it) }

internal fun constantTimeEquals(a: String, b: String): Boolean {
    val left = a.toByteArray(Charsets.UTF_8)
    val right = b.toByteArray(Charsets.UTF_8)
    var diff = left.size xor right.size
    for (i in 0 until maxOf(left.size, right.size)) {
        val l = if (i < left.size) left[i].toInt() else 0
        val r = if (i < right.size) right[i].toInt() else 0
        diff = diff or (l xor r)
    }
    return diff == 0
}

/** 同法重试守卫：同一「工具+参数指纹」连续失败满 2 次后拒绝第 3 次，成功或 10 分钟冷却清零。 */
class RetryGuard(
    private val maxFailures: Int = 2,
    private val coolDownMs: Long = 10 * 60_000L,
) {
    private data class Entry(var failures: Int, var lastTs: Long)
    private val entries = HashMap<String, Entry>()

    private fun key(tool: String, fp: String) = "$tool#$fp"

    @Synchronized
    fun checkAllowed(tool: String, argsFingerprint: String) {
        val k = key(tool, argsFingerprint)
        val e = entries[k] ?: return
        if (SystemClock.elapsedRealtime() - e.lastTs > coolDownMs) {
            entries.remove(k); return
        }
        if (e.failures >= maxFailures) throw GatewayError(
            ErrorCode.E_RETRY_EXHAUSTED,
            "同一调用已连续失败 ${e.failures} 次，拒绝第 ${e.failures + 1} 次相同尝试",
            retryable = false,
            fallback = "换通道/换参数，或按站规输出失败报告收尾",
        )
    }

    @Synchronized
    fun recordFailure(tool: String, argsFingerprint: String) {
        val e = entries.getOrPut(key(tool, argsFingerprint)) { Entry(0, 0) }
        e.failures += 1
        e.lastTs = SystemClock.elapsedRealtime()
    }

    @Synchronized
    fun recordSuccess(tool: String, argsFingerprint: String) {
        entries.remove(key(tool, argsFingerprint))
    }
}

/** 网关 token 同步读取/生成/落盘（先落盘再返回，write 返回 false 一律抛错）。 */
class TokenStore(
    private val read: () -> String?,
    private val write: (String) -> Boolean,
    private val generate: () -> String = { newToken() },
) {
    private var cached: String? = null

    @Synchronized
    fun current(): String {
        cached?.let { return it }
        read()?.takeIf { it.isNotBlank() }?.let { cached = it; return it }
        val fresh = generate()
        if (!write(fresh)) throw IllegalStateException("网关 token 落盘失败，拒绝交出未持久化的 token")
        cached = fresh
        return fresh
    }

    companion object {
        fun newToken(): String = randomHex128()
    }
}

/** MCP Bearer 常量时间鉴权 + 串行失败退避。 */
class BearerAuthGuard(
    private val expected: String,
    private val freeAttempts: Int = 3,
    private val stepDelayMs: Long = 250,
    private val maxDelayMs: Long = 2_000,
) {
    data class Verdict(val allowed: Boolean, val delayMs: Long)
    private var consecutiveFailures = 0

    @Synchronized
    fun check(authorizationHeader: String?): Verdict {
        val presented = authorizationHeader?.takeIf { it.startsWith("Bearer ") }?.removePrefix("Bearer ")
        if (presented != null && constantTimeEquals(presented, expected)) {
            consecutiveFailures = 0
            return Verdict(allowed = true, delayMs = 0)
        }
        consecutiveFailures++
        val delay = ((consecutiveFailures - freeAttempts).coerceAtLeast(0) * stepDelayMs).coerceAtMost(maxDelayMs)
        return Verdict(allowed = false, delayMs = delay)
    }

    companion object {
        fun constantTimeEquals(a: String, b: String): Boolean = dev.magina.gateway.core.constantTimeEquals(a, b)
    }
}
