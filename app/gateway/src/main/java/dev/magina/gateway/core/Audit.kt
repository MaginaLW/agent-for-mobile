package dev.magina.gateway.core

import android.content.Context
import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile
import java.nio.charset.StandardCharsets
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.atomic.AtomicLong

/** 审计参数先复制；type_text 只落长度和摘要，绝不落输入明文。 */
internal fun sanitizeAuditArgs(tool: String, args: JSONObject): JSONObject {
    val sanitized = JSONObject(args.toString())
    if (tool == "type_text") {
        val text = sanitized.optString("text")
        sanitized.remove("text")
        sanitized.put("text_length", text.length).put("text_sha256", sha256Hex(text))
    }
    return sanitized
}

internal fun buildAuditLine(
    timestamp: String,
    auditId: String,
    tool: String,
    args: JSONObject,
    okCode: String,
    channel: String,
    elapsedMs: Long,
    note: String,
): JSONObject = JSONObject()
    .put("t", timestamp).put("id", auditId).put("tool", tool).put("args", args)
    .put("result", okCode).put("channel", channel).put("ms", elapsedMs).put("note", note)

/** 审计 jsonl 写入器：落盘 filesDir/audit/YYYYMMDD.jsonl，保留 30 天并统计写盘失败次数。 */
class Audit(private val dirProvider: () -> File) {
    constructor(appContext: Context) : this({ File(appContext.filesDir, "audit") })

    private val seq = AtomicLong(0)
    private val day = SimpleDateFormat("yyyyMMdd", Locale.US)
    private val iso = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS", Locale.US)
    private val failures = AtomicLong(0)
    private var prunedDay: String? = null

    val writeFailures: Long get() = failures.get()
    fun auditDirectory(): File = dirProvider()
    fun nextId(): String = "a-%06d".format(seq.incrementAndGet())

    @Synchronized
    fun write(
        auditId: String,
        tool: String,
        args: JSONObject,
        okCode: String,
        channel: String,
        elapsedMs: Long,
        note: String = "",
    ) {
        val today = day.format(Date())
        val dir = runCatching {
            dirProvider().apply { mkdirs() }.also { d ->
                val line = buildAuditLine(iso.format(Date()), auditId, tool, args, okCode, channel, elapsedMs, note)
                File(d, "$today.jsonl").appendText(line.toString() + "\n")
            }
        }.getOrElse {
            failures.incrementAndGet()
            return
        }
        if (prunedDay == today) return
        prunedDay = today
        runCatching {
            val cutoff = System.currentTimeMillis() - RETENTION_DAYS * DAY_MS
            dir.listFiles { f -> f.isFile && f.name.endsWith(".jsonl") }
                ?.filter { it.lastModified() < cutoff }
                ?.forEach { it.delete() }
        }
    }

    companion object {
        const val RETENTION_DAYS = 30L
        private const val DAY_MS = 24L * 60 * 60 * 1000
    }
}

enum class AuditFilter(val label: String) {
    ALL("全部"), FAILURES("失败"), SAFETY("安全"), MACRO("宏子步"),
}

data class AuditRecord(
    val timestamp: String,
    val id: String,
    val tool: String,
    val result: String,
    val channel: String,
    val elapsedMs: Long,
    val note: String,
    val argsSummary: String,
    val isMacroChild: Boolean,
    val isSafetyEvent: Boolean,
    val isFailure: Boolean,
)

data class AuditDaySummary(
    val dayKey: String,
    val totalCount: Int,
    val okCount: Int,
    val failureCount: Int,
    val safetyCount: Int,
    val macroCount: Int,
    val malformedLines: Int,
    val macroExecCount: Int = 0,
    val topFailureCode: String? = null,
)

data class AuditPage(
    val dayKey: String?,
    val availableDays: List<String>,
    val summary: AuditDaySummary?,
    val records: List<AuditRecord>,
)

/** 纯 Kotlin 只读审计日志读取器：读有界尾部切片、跳过损坏行并脱敏摘要。 */
object AuditLogReader {
    const val DEFAULT_LIMIT = 80
    const val MAX_LIMIT = 500
    const val MAX_READ_BYTES = 1_048_576L
    private const val ARGS_SUMMARY_LIMIT = 120
    private val DAY_FILE_REGEX = Regex("^(\\d{8})\\.jsonl$")
    private val SAFETY_RESULTS = setOf(
        ErrorCode.E_BLOCKED.name, ErrorCode.E_CONFIRM_REQUIRED.name,
        ErrorCode.E_CONFIRM_TIMEOUT.name, ErrorCode.E_STALE_REF.name,
    )
    private val SENSITIVE_ARG_KEYS = setOf("text", "message", "content", "token", "authorization")

    fun listDays(dir: File): List<String> = dir.takeIf { it.isDirectory }?.listFiles()
        ?.mapNotNull { f -> if (f.isFile) DAY_FILE_REGEX.matchEntire(f.name)?.groupValues?.get(1) else null }
        ?.sortedDescending().orEmpty()

    fun readDay(
        dir: File,
        requestedDay: String? = null,
        filter: AuditFilter = AuditFilter.ALL,
        limit: Int = DEFAULT_LIMIT,
    ): AuditPage {
        val days = listDays(dir)
        if (days.isEmpty()) return AuditPage(null, emptyList(), null, emptyList())
        val dayKey = requestedDay?.takeIf { it in days } ?: days.first()
        val file = File(dir, "$dayKey.jsonl")
        if (!file.isFile) return AuditPage(dayKey, days, null, emptyList())

        var total = 0; var ok = 0; var fail = 0; var safety = 0; var macro = 0; var macroExec = 0; var malformed = 0
        val failCounts = HashMap<String, Int>()
        val parsed = ArrayList<AuditRecord>()
        for (raw in readBoundedLines(file)) {
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) continue
            val rec = parseLine(trimmed)
            if (rec == null) { malformed++; continue }
            total++
            if (rec.isFailure) { fail++; failCounts[rec.result] = (failCounts[rec.result] ?: 0) + 1 } else ok++
            if (rec.isSafetyEvent) safety++
            if (rec.isMacroChild) macro++
            if (rec.tool == "skill_macro_exec") macroExec++
            parsed.add(rec)
        }
        val topFail = failCounts.entries
            .minWithOrNull(compareByDescending<Map.Entry<String, Int>> { it.value }.thenBy { it.key })?.key
        val filtered = parsed.asReversed().filter {
            when (filter) {
                AuditFilter.ALL -> true
                AuditFilter.FAILURES -> it.isFailure
                AuditFilter.SAFETY -> it.isSafetyEvent
                AuditFilter.MACRO -> it.isMacroChild
            }
        }.take(limit.coerceIn(1, MAX_LIMIT))
        return AuditPage(
            dayKey = dayKey,
            availableDays = days,
            summary = AuditDaySummary(dayKey, total, ok, fail, safety, macro, malformed, macroExec, topFail),
            records = filtered,
        )
    }

    internal fun summarizeArgs(args: JSONObject?): String {
        if (args == null || args.length() == 0) return ""
        val joined = args.keys().asSequence().toList().sorted().joinToString(", ") { k ->
            val v = args.opt(k)
            if (k.lowercase() in SENSITIVE_ARG_KEYS) "$k=<redacted:${v?.toString()?.length ?: 0}>"
            else "$k=" + when (v) {
                null, JSONObject.NULL -> "null"
                is String -> v.replace('\n', ' ').replace('\r', ' ').take(40)
                else -> v.toString().take(40)
            }
        }
        return if (joined.length <= ARGS_SUMMARY_LIMIT) joined else joined.take(ARGS_SUMMARY_LIMIT - 1) + "…"
    }

    private fun parseLine(line: String): AuditRecord? {
        val obj = runCatching { JSONObject(line) }.getOrNull() ?: return null
        val tool = obj.optString("tool").trim()
        val result = obj.optString("result").trim()
        if (tool.isEmpty() || result.isEmpty()) return null
        val note = obj.optString("note")
        return AuditRecord(
            timestamp = obj.optString("t"),
            id = obj.optString("id"),
            tool = tool,
            result = result,
            channel = obj.optString("channel"),
            elapsedMs = obj.optLong("ms", 0L),
            note = note,
            argsSummary = summarizeArgs(obj.optJSONObject("args")),
            isMacroChild = note.contains("origin=macro"),
            isSafetyEvent = result in SAFETY_RESULTS || note.contains("confirmation=") || note.contains("risk=confirmation_required"),
            isFailure = result != "OK",
        )
    }

    private fun readBoundedLines(file: File): List<String> {
        val len = file.length()
        if (len <= 0L) return emptyList()
        if (len <= MAX_READ_BYTES) return runCatching { file.readLines(StandardCharsets.UTF_8) }.getOrDefault(emptyList())
        return runCatching {
            RandomAccessFile(file, "r").use { raf ->
                raf.seek(len - MAX_READ_BYTES)
                val buf = ByteArray(MAX_READ_BYTES.toInt())
                var read = 0
                while (read < buf.size) {
                    val n = raf.read(buf, read, buf.size - read)
                    if (n <= 0) break
                    read += n
                }
                val text = String(buf, 0, read, StandardCharsets.UTF_8)
                val nl = text.indexOf('\n')
                if (nl >= 0) text.substring(nl + 1).lines() else emptyList()
            }
        }.getOrDefault(emptyList())
    }
}
