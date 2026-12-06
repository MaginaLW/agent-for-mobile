package dev.magina.gateway.notification

import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.core.InputCommitEvidence
import org.json.JSONArray
import org.json.JSONObject

const val VISIBILITY_SECRET: Int = -1

enum class NotificationAccessState { PERMISSION_MISSING, SERVICE_DISCONNECTED, QUERY_FAILED_SECURITY, QUERY_FAILED_ERROR, CONNECTED }

data class RawNotificationRecord(
    val key: String,
    val packageName: String,
    val postTime: Long,
    val title: String?,
    val text: String?,
    val visibility: Int,
    val ongoing: Boolean,
    val hasActions: Boolean,
    val hasRemoteInput: Boolean,
)

data class NotificationListQuery(val targetPackage: String?, val limit: Int)

/** L3 通知只读快照纯 Kotlin 策略层（隔离自身审批通知与敏感黑名单应用）。 */
object NotificationSnapshotPolicy {
    const val DEFAULT_LIMIT = 20
    const val MIN_LIMIT = 1
    const val MAX_LIMIT = 50
    const val MAX_TITLE_LENGTH = 120
    const val MAX_TEXT_LENGTH = 240
    private val ALLOWED_KEYS = setOf("package", "limit")
    private val WHITESPACE = Regex("\\s+")

    fun parseQuery(
        args: JSONObject,
        resolvePackage: (String) -> String,
        isBlockedApp: (String?) -> Boolean,
    ): NotificationListQuery {
        val unknown = args.keys().asSequence().filter { it !in ALLOWED_KEYS }.toList()
        if (unknown.isNotEmpty()) throw notifErr(ErrorCode.E_INVALID_ARG, "notifications_list 存在未声明参数：${unknown.joinToString(", ")}")

        val targetPackage = when (val raw = args.opt("package")) {
            null, JSONObject.NULL -> null
            is String -> raw.trim().takeIf { it.isNotEmpty() }?.let { trimmed ->
                resolvePackage(trimmed).also { resolved ->
                    if (isBlockedApp(resolved)) throw GatewayError(
                        ErrorCode.E_BLOCKED, "目标应用（$resolved）属于敏感黑名单，拒绝读取通知",
                        channel = "safety", retryable = false, fallback = "按站规不得读取敏感黑名单应用通知",
                    )
                }
            }
            else -> throw notifErr(ErrorCode.E_INVALID_ARG, "package 参数必须为字符串")
        }

        val limit = when (val raw = args.opt("limit")) {
            null, JSONObject.NULL -> DEFAULT_LIMIT
            is Int -> raw.takeIf { it in MIN_LIMIT..MAX_LIMIT } ?: throw invalidLimitError()
            is Long -> raw.takeIf { it in MIN_LIMIT.toLong()..MAX_LIMIT.toLong() }?.toInt() ?: throw invalidLimitError()
            else -> throw invalidLimitError()
        }
        return NotificationListQuery(targetPackage, limit)
    }

    fun evaluate(
        state: NotificationAccessState,
        records: List<RawNotificationRecord>,
        query: NotificationListQuery,
        selfPackageName: String,
        isBlockedApp: (String?) -> Boolean,
    ): JSONObject {
        when (state) {
            NotificationAccessState.PERMISSION_MISSING -> throw notifErr(
                ErrorCode.E_PERM_MISSING, "未授予执行网关通知使用权（NotificationListenerService）",
                "在网关主界面点「开启通知使用权（L3 只读通道）」并授权后重试",
            )
            NotificationAccessState.QUERY_FAILED_SECURITY -> throw notifErr(
                ErrorCode.E_PERM_MISSING, "读取系统通知被系统拒绝（SecurityException）",
                "在系统设置重新确认「执行网关」的通知使用权后重试",
            )
            NotificationAccessState.SERVICE_DISCONNECTED -> throw notifErr(
                ErrorCode.E_CHANNEL_DOWN, "通知监听服务未连接（GatewayNotificationListenerService 未就绪）",
                "确认已开启通知使用权；若刚授权或系统回收，请等待绑定或重新开关通知使用权后重试",
            )
            NotificationAccessState.QUERY_FAILED_ERROR -> throw notifErr(
                ErrorCode.E_CHANNEL_DOWN, "读取系统活动通知失败",
                "稍后重试；若持续失败请在网关主界面核对通知读取通道状态",
            )
            NotificationAccessState.CONNECTED -> Unit
        }

        var selfExcluded = 0
        var blockedFiltered = 0
        val matched = ArrayList<Triple<String, Long, JSONObject>>()
        for (r in records) {
            when {
                r.packageName == selfPackageName -> selfExcluded++
                isBlockedApp(r.packageName) -> blockedFiltered++
                query.targetPackage == null || r.packageName == query.targetPackage -> matched.add(project(r))
            }
        }
        matched.sortWith(compareByDescending<Triple<String, Long, JSONObject>> { it.second }.thenBy { it.first })
        val limited = matched.take(query.limit)
        return JSONObject()
            .put("notifications", JSONArray(limited.map { it.third }))
            .put("count", limited.size)
            .put("matched_count", matched.size)
            .put("total_active", records.size)
            .put("blocked_filtered_count", blockedFiltered)
            .put("self_excluded_count", selfExcluded)
            .put("truncated", matched.size > query.limit)
            .put("filter_package", query.targetPackage ?: JSONObject.NULL)
            .put("limit", query.limit)
            .put("channel_state", "connected")
    }

    private fun project(r: RawNotificationRecord): Triple<String, Long, JSONObject> {
        val id = "n-" + InputCommitEvidence.sha256(r.key).take(12)
        val title: String
        val text: String
        val redacted: Boolean
        val reason: String?
        if (r.visibility == VISIBILITY_SECRET) {
            title = ""; text = ""; redacted = true; reason = "secret_visibility"
        } else {
            title = cleanText(r.title, MAX_TITLE_LENGTH)
            text = cleanText(r.text, MAX_TEXT_LENGTH)
            redacted = title.isEmpty() && text.isEmpty()
            reason = if (redacted) "content_unavailable" else null
        }
        val json = JSONObject()
            .put("id", id).put("package", r.packageName).put("post_time", r.postTime)
            .put("title", title).put("text", text).put("ongoing", r.ongoing)
            .put("has_actions", r.hasActions).put("has_remote_input", r.hasRemoteInput)
            .put("content_redacted", redacted).put("redaction_reason", reason ?: JSONObject.NULL)
        return Triple(id, r.postTime, json)
    }

    private fun cleanText(raw: String?, maxLen: Int): String =
        raw.orEmpty().trim().replace(WHITESPACE, " ").let { if (it.length <= maxLen) it else it.take(maxLen - 1) + "…" }

    private fun notifErr(code: ErrorCode, msg: String, fallback: String = "") =
        GatewayError(code, msg, channel = "notif", retryable = false, fallback = fallback)

    private fun invalidLimitError() = notifErr(ErrorCode.E_INVALID_ARG, "limit 必须为 $MIN_LIMIT..$MAX_LIMIT 的整数")
}
