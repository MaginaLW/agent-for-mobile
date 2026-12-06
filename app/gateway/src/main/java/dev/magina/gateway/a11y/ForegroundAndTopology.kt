package dev.magina.gateway.a11y

import android.graphics.Rect
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import org.json.JSONArray
import org.json.JSONObject

/** 纯整数矩形（零 Android 依赖，供 JVM 单测与 a11y/vision/tools/debug 共用）。 */
internal data class IntRect(val left: Int, val top: Int, val right: Int, val bottom: Int) {
    val width: Int get() = (right - left).coerceAtLeast(0)
    val height: Int get() = (bottom - top).coerceAtLeast(0)
    val isEmpty: Boolean get() = left >= right || top >= bottom
    val area: Long get() = width.toLong() * height.toLong()
    val centerX: Int get() = left + (right - left) / 2
    val centerY: Int get() = top + (bottom - top) / 2
    fun contains(x: Int, y: Int): Boolean = !isEmpty && x in left until right && y in top until bottom
    fun containsInclusive(x: Int, y: Int): Boolean = x in left..right && y in top..bottom
    fun containsRect(other: IntRect): Boolean =
        !isEmpty && left <= other.left && top <= other.top && right >= other.right && bottom >= other.bottom
}

internal fun Rect.toIntRect(): IntRect = IntRect(left, top, right, bottom)

// ---------- 窗口拓扑（单窗 / 同应用平行视界 / 异包或未知多窗 fail-closed） ----------

internal data class AppWindowSlice(
    val windowId: Int,
    val rootPackage: String?,
    val left: Int,
    val top: Int,
    val right: Int,
    val bottom: Int,
) {
    val width: Int get() = (right - left).coerceAtLeast(0)
    val height: Int get() = (bottom - top).coerceAtLeast(0)
    val hasPositiveArea: Boolean get() = width > 0 && height > 0
    val centerX: Int get() = left + (right - left) / 2
    val centerY: Int get() = top + (bottom - top) / 2
    fun contains(x: Int, y: Int): Boolean = hasPositiveArea && x in left until right && y in top until bottom
}

internal enum class WindowTopology(val wireName: String) {
    NONE("none"),
    SINGLE("single"),
    SAME_APP_MULTI("same_app_multi"),
    CROSS_OR_UNKNOWN_MULTI("cross_or_unknown_multi"),
}

private const val MULTI_PANE_CENTER_SPREAD_THRESHOLD_PX = 80
internal const val TRANSIENT_MULTI_WINDOW_MAX_REREADS = 4
internal const val TRANSIENT_MULTI_WINDOW_REREAD_INTERVAL_MS = 80L

internal fun classifyWindowTopology(slices: List<AppWindowSlice>): WindowTopology {
    val visible = slices.filter { it.hasPositiveArea }
    if (visible.isEmpty()) return WindowTopology.NONE
    if (visible.size == 1) return WindowTopology.SINGLE
    val pkgs = visible.map { it.rootPackage?.trim().orEmpty() }
    return if (pkgs.none { it.isEmpty() } && pkgs.distinct().size == 1) {
        WindowTopology.SAME_APP_MULTI
    } else {
        WindowTopology.CROSS_OR_UNKNOWN_MULTI
    }
}

/** 仅当异包/未知多窗里恰好只有 1 个非空包且存在空白瞬态切片时才允许短重读。 */
internal fun isTransientUnknownMultiWindow(slices: List<AppWindowSlice>): Boolean {
    if (classifyWindowTopology(slices) != WindowTopology.CROSS_OR_UNKNOWN_MULTI) return false
    val pkgs = slices.filter { it.hasPositiveArea }.map { it.rootPackage?.trim().orEmpty() }
    return pkgs.any { it.isEmpty() } && pkgs.filter { it.isNotEmpty() }.distinct().size == 1
}

internal data class SettledSnapshotWindows<W>(
    val windows: List<W>,
    val slices: List<AppWindowSlice>,
    val topology: WindowTopology,
)

internal fun <W> settleSnapshotWindows(
    readWindows: () -> List<W>,
    extractSlices: (List<W>) -> List<AppWindowSlice>,
    sleep: (Long) -> Unit,
    maxRereads: Int = TRANSIENT_MULTI_WINDOW_MAX_REREADS,
    intervalMs: Long = TRANSIENT_MULTI_WINDOW_REREAD_INTERVAL_MS,
): SettledSnapshotWindows<W> {
    var current = readWindows()
    var slices = extractSlices(current)
    var rereads = 0
    while (isTransientUnknownMultiWindow(slices) && rereads < maxRereads) {
        sleep(intervalMs)
        rereads++
        current = readWindows()
        slices = extractSlices(current)
    }
    val topology = classifyWindowTopology(slices)
    if (topology == WindowTopology.CROSS_OR_UNKNOWN_MULTI) throw GatewayError(
        ErrorCode.E_BLOCKED,
        "检测到跨应用或归属未知的多窗口（分屏/悬浮窗），已拒绝混采快照",
        channel = "a11y",
        fallback = "关闭无关分屏或悬浮小窗，保留单应用全屏或同应用平行视界后重试",
    )
    return SettledSnapshotWindows(current, slices, topology)
}

internal fun assignWindowPanes(slices: List<AppWindowSlice>): Map<Int, String> {
    val visible = slices.filter { it.hasPositiveArea }
    if (visible.isEmpty()) return emptyMap()
    if (visible.size == 1) return mapOf(visible.single().windowId to "full")
    val xSpread = visible.maxOf { it.centerX } - visible.minOf { it.centerX }
    val ySpread = visible.maxOf { it.centerY } - visible.minOf { it.centerY }
    if (maxOf(xSpread, ySpread) < MULTI_PANE_CENTER_SPREAD_THRESHOLD_PX) {
        return visible.associate { it.windowId to "full" }
    }
    val horizontal = xSpread >= ySpread
    val sorted = visible.sortedWith(
        compareBy<AppWindowSlice> { if (horizontal) it.centerX else it.centerY }.thenBy { it.windowId },
    )
    return sorted.mapIndexed { idx, s ->
        s.windowId to when (idx) {
            0 -> if (horizontal) "left" else "top"
            sorted.lastIndex -> if (horizontal) "right" else "bottom"
            else -> "middle"
        }
    }.toMap()
}

internal fun matchSliceForPoint(slices: List<AppWindowSlice>, x: Int, y: Int): AppWindowSlice? =
    slices.filter { it.contains(x, y) }
        .minWithOrNull(compareBy<AppWindowSlice> { it.width.toLong() * it.height.toLong() }.thenBy { it.windowId })

// ---------- 前台窗口身份追踪 ----------

internal enum class ForegroundWindowType { APPLICATION, INPUT_METHOD, OTHER }

internal data class ForegroundWindow(
    val id: Int,
    val type: ForegroundWindowType,
    val isActive: Boolean = false,
    val isFocused: Boolean = false,
)

internal sealed interface ForegroundIdentity {
    data object Unknown : ForegroundIdentity
    data class Known(
        val windowId: Int,
        val packageName: String,
        val activityName: String,
        val bootstrapped: Boolean = false,
    ) : ForegroundIdentity
}

internal enum class ForegroundUnknownReason {
    NONE, IDENTITY_UNSET, NO_APPLICATION_WINDOW, WINDOW_ID_MISMATCH, CROSS_APP_MULTI_WINDOW,
}

internal data class ResolvedForeground(
    val known: Boolean,
    val packageName: String,
    val activityName: String,
    val reason: ForegroundUnknownReason = ForegroundUnknownReason.NONE,
    val bootstrapped: Boolean = false,
)

internal fun resolveForeground(
    identity: ForegroundIdentity,
    applicationWindowId: Int?,
    applicationWindowPackageName: String?,
): ResolvedForeground =
    if (identity is ForegroundIdentity.Known && identity.windowId == applicationWindowId) {
        ResolvedForeground(true, identity.packageName, identity.activityName, bootstrapped = identity.bootstrapped)
    } else {
        ResolvedForeground(
            known = false,
            packageName = if (applicationWindowId != null) applicationWindowPackageName.orEmpty() else "",
            activityName = "",
            reason = when {
                applicationWindowId == null -> ForegroundUnknownReason.NO_APPLICATION_WINDOW
                identity is ForegroundIdentity.Known -> ForegroundUnknownReason.WINDOW_ID_MISMATCH
                else -> ForegroundUnknownReason.IDENTITY_UNSET
            },
        )
    }

internal enum class ForegroundEventDecision {
    ACCEPTED, PENDING, PUBLISHED_PENDING, DROPPED_NO_PACKAGE,
    DROPPED_NOT_SELECTED, DROPPED_NO_CANDIDATE, BOOTSTRAPPED, SAME_PACKAGE_WINDOW_SWITCH,
}

internal data class ForegroundEventRecord(
    val seq: Long,
    val atMillis: Long,
    val kind: String,
    val eventWindowId: Int,
    val packageName: String,
    val activityName: String,
    val decision: ForegroundEventDecision,
    val selectedApplicationWindowId: Int?,
    val windows: List<ForegroundWindow>,
)

/** 保存通过窗口归属校验的 package/activity 原子身份（支持冷启动自举与同包切窗延续）。 */
internal class ForegroundWindowTracker(
    private val clock: () -> Long = System::currentTimeMillis,
) {
    @Volatile private var identity: ForegroundIdentity = ForegroundIdentity.Unknown
    private val pendingCandidates = LinkedHashMap<Int, ForegroundIdentity.Known>()
    private val recent = ArrayDeque<ForegroundEventRecord>()
    private var seq = 0L

    fun current(): ForegroundIdentity = identity

    @Synchronized fun recentEvents(): List<ForegroundEventRecord> = recent.toList()

    @Synchronized
    fun onWindowStateChanged(
        eventWindowId: Int,
        packageName: String?,
        activityName: String?,
        windows: List<ForegroundWindow>,
    ): Boolean {
        val selectedId = appWindow(windows)?.id
        val pkg = packageName?.takeIf { it.isNotEmpty() }
        if (pkg == null) {
            pendingCandidates.remove(eventWindowId)
            record("window_state", eventWindowId, "", activityName.orEmpty(), ForegroundEventDecision.DROPPED_NO_PACKAGE, selectedId, windows)
            return false
        }
        val candidate = ForegroundIdentity.Known(eventWindowId, pkg, activityName.orEmpty())
        if (selectedId == eventWindowId) {
            pendingCandidates.clear()
            identity = candidate
            record("window_state", eventWindowId, pkg, candidate.activityName, ForegroundEventDecision.ACCEPTED, selectedId, windows)
            return true
        }
        if (windows.none { it.id == eventWindowId }) {
            pendingCandidates[eventWindowId] = candidate
            record("window_state", eventWindowId, pkg, candidate.activityName, ForegroundEventDecision.PENDING, selectedId, windows)
        } else {
            pendingCandidates.remove(eventWindowId)
            record("window_state", eventWindowId, pkg, candidate.activityName, ForegroundEventDecision.DROPPED_NOT_SELECTED, selectedId, windows)
        }
        return false
    }

    /** 冷启动自举：仅在从未建立身份时用活动应用窗口自报包名建 package 级身份（activityName 留空）。 */
    @Synchronized
    fun bootstrapFromWindow(applicationWindowId: Int, packageName: String, windows: List<ForegroundWindow>): Boolean {
        if (identity !is ForegroundIdentity.Unknown || packageName.isEmpty()) return false
        return publishPackageOnly("bootstrap", ForegroundEventDecision.BOOTSTRAPPED, applicationWindowId, packageName, windows)
    }

    /** 同应用平行视界内切窗延续 package 级身份，并清空旧 Activity。 */
    @Synchronized
    fun continueSamePackageWindow(applicationWindowId: Int, packageName: String, windows: List<ForegroundWindow>): Boolean {
        val cur = identity as? ForegroundIdentity.Known ?: return false
        if (packageName.isEmpty() || cur.packageName != packageName || cur.windowId == applicationWindowId) return false
        if (windows.none { it.id == cur.windowId && it.type == ForegroundWindowType.APPLICATION }) return false
        return publishPackageOnly("same_package_switch", ForegroundEventDecision.SAME_PACKAGE_WINDOW_SWITCH, applicationWindowId, packageName, windows)
    }

    private fun publishPackageOnly(
        kind: String, decision: ForegroundEventDecision, winId: Int, pkg: String, windows: List<ForegroundWindow>,
    ): Boolean {
        if (appWindow(windows)?.id != winId) return false
        identity = ForegroundIdentity.Known(winId, pkg, "", bootstrapped = true)
        record(kind, winId, pkg, "", decision, winId, windows)
        return true
    }

    @Synchronized
    fun onWindowsChanged(windows: List<ForegroundWindow>): Boolean {
        val selectedId = appWindow(windows)?.id
        val candidate = selectedId?.let { pendingCandidates[it] }
        pendingCandidates.clear()
        val decision = if (candidate != null) {
            identity = candidate
            ForegroundEventDecision.PUBLISHED_PENDING
        } else {
            ForegroundEventDecision.DROPPED_NO_CANDIDATE
        }
        record("windows_changed", selectedId ?: -1, candidate?.packageName.orEmpty(), candidate?.activityName.orEmpty(), decision, selectedId, windows)
        return candidate != null
    }

    private fun record(
        kind: String, winId: Int, pkg: String, act: String,
        decision: ForegroundEventDecision, selectedId: Int?, windows: List<ForegroundWindow>,
    ) {
        recent.addLast(ForegroundEventRecord(++seq, clock(), kind, winId, pkg, act, decision, selectedId, windows))
        while (recent.size > RECENT_CAPACITY) recent.removeFirst()
    }

    private fun appWindow(windows: List<ForegroundWindow>): ForegroundWindow? =
        windows.firstOrNull { it.type == ForegroundWindowType.APPLICATION && it.isActive }
            ?: windows.firstOrNull { it.type == ForegroundWindowType.APPLICATION && it.isFocused }

    private companion object {
        const val RECENT_CAPACITY = 24
    }
}

// ---------- 节点属性与前台诊断格式化 ----------

internal object A11yDiagnosticsFormatter {
    fun identitySourceName(r: ResolvedForeground): String = when {
        !r.known -> "unknown"
        r.bootstrapped -> "bootstrap"
        else -> "event"
    }

    fun windowTypeName(type: Int): String = when (type) {
        AccessibilityWindowInfo.TYPE_APPLICATION -> "application"
        AccessibilityWindowInfo.TYPE_INPUT_METHOD -> "input_method"
        AccessibilityWindowInfo.TYPE_SYSTEM -> "system"
        AccessibilityWindowInfo.TYPE_ACCESSIBILITY_OVERLAY -> "a11y_overlay"
        AccessibilityWindowInfo.TYPE_SPLIT_SCREEN_DIVIDER -> "split_divider"
        else -> "other_$type"
    }

    fun roleOf(n: AccessibilityNodeInfo): String {
        val cls = n.className?.toString().orEmpty()
        return when {
            n.isEditable -> "input"
            n.isCheckable -> "switch"
            n.isScrollable -> "list"
            n.isClickable && cls.contains("Image") -> "icon_button"
            n.isClickable -> "button"
            cls.contains("TextView") -> "text"
            else -> cls.substringAfterLast('.').ifEmpty { "node" }
        }
    }

    fun flagsOf(n: AccessibilityNodeInfo): String = buildString {
        if (n.isClickable) append('C')
        if (n.isLongClickable) append('L')
        if (n.isEditable) append('E')
        if (n.isScrollable) append('S')
        if (n.isCheckable) append('K')
        if (n.isChecked) append('k')
        if (n.isFocused) append('F')
        if (!n.isEnabled) append('x')
    }

    fun buildForegroundDiagnosticsJson(
        currentWindows: List<AccessibilityWindowInfo>,
        selected: AccessibilityWindowInfo?,
        topology: WindowTopology,
        resolved: ResolvedForeground,
        identity: ForegroundIdentity,
        recentEvents: List<ForegroundEventRecord>,
        revision: Long,
        nowMs: Long = System.currentTimeMillis(),
    ): JSONObject {
        val windowsJson = JSONArray().apply {
            for (w in currentWindows) {
                val b = Rect().also(w::getBoundsInScreen)
                put(JSONObject()
                    .put("id", w.id).put("type", windowTypeName(w.type))
                    .put("active", w.isActive).put("focused", w.isFocused)
                    .put("root_package", runCatching { w.root?.packageName?.toString() }.getOrNull() ?: JSONObject.NULL)
                    .put("title", w.title?.toString().orEmpty())
                    .put("bounds", JSONArray(listOf(b.left, b.top, b.right, b.bottom))))
            }
        }
        val eventsJson = JSONArray().apply {
            for (r in recentEvents) {
                put(JSONObject()
                    .put("seq", r.seq).put("at_ms", r.atMillis).put("kind", r.kind)
                    .put("window_id", r.eventWindowId).put("package", r.packageName).put("activity", r.activityName)
                    .put("decision", r.decision.name.lowercase())
                    .put("selected_window_id", r.selectedApplicationWindowId ?: JSONObject.NULL)
                    .put("windows", r.windows.joinToString(",") {
                        "${it.id}:${it.type.name}:${if (it.isActive) "a" else "-"}${if (it.isFocused) "f" else "-"}"
                    }))
            }
        }
        return JSONObject()
            .put("package", resolved.packageName).put("activity", resolved.activityName)
            .put("foreground_known", resolved.known)
            .put("foreground_reason", resolved.reason.name.lowercase())
            .put("foreground_identity_source", identitySourceName(resolved))
            .put("window_topology", topology.wireName)
            .put("selected_window_id", selected?.id ?: JSONObject.NULL)
            .put("tracked_identity", (identity as? ForegroundIdentity.Known)?.let {
                JSONObject().put("window_id", it.windowId).put("package", it.packageName)
                    .put("activity", it.activityName).put("bootstrapped", it.bootstrapped)
            } ?: JSONObject.NULL)
            .put("now_ms", nowMs).put("revision", revision)
            .put("windows", windowsJson).put("recent_events", eventsJson)
    }
}
