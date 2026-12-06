package dev.magina.gateway.a11y

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Bitmap
import android.graphics.Path
import android.graphics.Rect
import android.os.Bundle
import android.os.SystemClock
import android.util.Log
import android.view.Display
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.ocr.OcrEngine
import dev.magina.gateway.overlay.ConfirmOverlay
import dev.magina.gateway.vision.appWindowElementCap
import dev.magina.gateway.vision.sparseWindowIds
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicLong

/** Gateway 自有非应用窗口（确认 overlay）和 IME 不进入 agent 的感知/ref 面。 */
internal fun shouldExposeWindow(
    windowType: Int,
    applicationWindowType: Int,
    inputMethodWindowType: Int,
    rootPackage: String?,
    ownPackage: String,
    confirmationAwaiting: Boolean,
): Boolean = windowType != inputMethodWindowType &&
    !(confirmationAwaiting && windowType != applicationWindowType) &&
    !(windowType != applicationWindowType && rootPackage == ownPackage)

/** Accessibility 节点身份编码（与 IME session id 独立命名空间）。 */
internal object FocusedInputIdentity {
    fun fromRefreshedNode(node: AccessibilityNodeInfo): String {
        val b = Rect().also(node::getBoundsInScreen)
        return compose(
            node.windowId, node.viewIdResourceName.orEmpty(), node.className?.toString().orEmpty(),
            node.packageName?.toString().orEmpty(), b.left, b.top, b.right, b.bottom,
        )
    }

    fun compose(
        windowId: Int, viewId: String, className: String, packageName: String,
        left: Int, top: Int, right: Int, bottom: Int,
    ): String = "$windowId|$viewId|$className|$packageName|$left,$top,$right,$bottom"
}

internal enum class UiRefSource(val prefix: Char) { A11Y('e'), OCR('o') }

internal data class SnapshotRefBatch(
    internal val sessionId: String,
    internal val generation: Long,
    val revision: Long,
) {
    internal fun reference(source: UiRefSource, ordinal: Int): String {
        require(ordinal > 0) { "ref ordinal 必须为正数" }
        return "${source.prefix}:$sessionId:${generation.toString(36)}:$ordinal"
    }
}

internal enum class UiRefLookupState { CURRENT, STALE, MISSING }
internal data class UiRefLookup<T>(val state: UiRefLookupState, val value: T? = null)

/** 不可重绑定的快照 ref 注册表（session + 单调 generation 区分当前/过期/不存在）。 */
internal class SnapshotRefRegistry<T>(
    private val sessionId: String = UUID.randomUUID().toString().replace("-", "").take(16),
) {
    init { require(sessionId.matches(Regex("[A-Za-z0-9]+"))) { "sessionId 只能含字母与数字" } }

    private val entries = LinkedHashMap<String, T>()
    private var generation = 0L
    private var activeBatch: SnapshotRefBatch? = null

    @Synchronized
    fun beginSnapshot(revision: Long): SnapshotRefBatch {
        check(generation != Long.MAX_VALUE) { "snapshot generation 已耗尽" }
        entries.clear()
        return SnapshotRefBatch(sessionId, ++generation, revision).also { activeBatch = it }
    }

    @Synchronized
    fun bind(batch: SnapshotRefBatch, source: UiRefSource, ordinal: Int, value: T): String {
        check(batch == activeBatch) { "不能向已过期 snapshot 绑定 ref" }
        val ref = batch.reference(source, ordinal)
        check(entries.putIfAbsent(ref, value) == null) { "同一 snapshot 内 ref 重复: $ref" }
        return ref
    }

    @Synchronized
    fun lookup(ref: String): UiRefLookup<T> {
        entries[ref]?.let { return UiRefLookup(UiRefLookupState.CURRENT, it) }
        val parts = ref.split(':')
        val valid = parts.size == 4 && parts[0].length == 1 &&
            (parts[0][0] == UiRefSource.A11Y.prefix || parts[0][0] == UiRefSource.OCR.prefix) &&
            parts[1] == sessionId && parts[3].toIntOrNull()?.let { it > 0 } == true
        val gen = if (valid) parts[2].toLongOrNull(36) else null
        return if (gen != null && gen != activeBatch?.generation) UiRefLookup(UiRefLookupState.STALE)
        else UiRefLookup(UiRefLookupState.MISSING)
    }

    @Synchronized fun current(ref: String): T? = entries[ref]
    @Synchronized fun replace(ref: String, value: T): Boolean =
        if (entries.containsKey(ref)) { entries[ref] = value; true } else false
    @Synchronized fun currentEntries(): List<Pair<String, T>> = entries.map { it.key to it.value }
}

/** 供 debug 扩展复用的原子窗口态快照（不把 debug P0 流程编进 release 主类）。 */
internal data class AtomicWindowState(
    val revision: Long,
    val foregroundKnown: Boolean,
    val windowId: Int,
    val packageName: String,
    val blockingOverlay: Boolean,
    val imeVisible: Boolean,
)

/** L4 UI 通道：事件驱动语义树、L5 OCR 融合、坐标手势、wait_for 与受控截图采集。 */
class GatewayA11yService : AccessibilityService() {

    companion object {
        private const val TAG = "gateway-a11y"
        private const val FUSE_FG_THRESHOLD = 5
        private const val FOREGROUND_SETTLE_ATTEMPTS = 5
        private const val FOREGROUND_SETTLE_INTERVAL_MS = 80L

        @Volatile var instance: GatewayA11yService? = null

        fun require(): GatewayA11yService = instance ?: throw GatewayError(
            ErrorCode.E_CHANNEL_DOWN, "无障碍服务未开启",
            channel = "a11y", fallback = "设置→无障碍→开启「执行网关」后重试",
        )
    }

    private val rev = AtomicLong(0)
    private val foregroundWindowTracker = ForegroundWindowTracker()
    @Volatile private var systemChromeWindowIds: Set<Int> = emptySet()

    private data class RefEntry(
        val node: AccessibilityNodeInfo?,
        val text: String,
        val label: String,
        val desc: String,
        val bounds: Rect,
        val snapRev: Long,
        val source: String,
        val windowId: Int = -1,
        val pane: String = "full",
        val confidence: Double? = null,
    )

    private val refs = SnapshotRefRegistry<RefEntry>()
    @Volatile private var lastSnapshotRev = -1L
    @Volatile private var lastVisionSenseError: String? = null
    private val shotExecutor = Executors.newSingleThreadExecutor()
    private val freshVisionSession = FreshVisionSession(::captureBitmapRetry) { revision }
    private val ocrCoordinator = A11yOcrCoordinator(
        freshVisionSession = freshVisionSession,
        captureRawBitmap = ::captureBitmap,
        captureRetriedBitmap = ::captureBitmapRetry,
        currentRevision = { revision },
        currentImeTop = {
            windows.firstOrNull { it.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD }
                ?.let { Rect().also(it::getBoundsInScreen).top } ?: Int.MAX_VALUE
        },
        currentBottomInset = ::systemBottomInset,
        displayMetrics = { resources.displayMetrics },
    )

    val revision: Long get() = rev.get()

    override fun onServiceConnected() {
        instance = this
        Log.i(TAG, "a11y connected")
    }

    override fun onDestroy() {
        instance = null
        shotExecutor.shutdown()
        super.onDestroy()
    }

    override fun onInterrupt() {}

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        event ?: return
        when (event.eventType) {
            AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED -> {
                rev.incrementAndGet()
                refreshSystemChromeWindowIds()
                foregroundWindowTracker.onWindowStateChanged(
                    event.windowId, event.packageName?.toString(), event.className?.toString(), foregroundWindows(),
                )
            }
            // 状态栏时钟/网速等系统装饰栏内容变化不推进页面 revision
            AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED ->
                if (event.windowId !in systemChromeWindowIds) rev.incrementAndGet()
            AccessibilityEvent.TYPE_WINDOWS_CHANGED -> {
                rev.incrementAndGet()
                refreshSystemChromeWindowIds()
                foregroundWindowTracker.onWindowsChanged(foregroundWindows())
            }
        }
    }

    private fun refreshSystemChromeWindowIds() {
        systemChromeWindowIds = runCatching {
            windows.filter { it.type == AccessibilityWindowInfo.TYPE_SYSTEM }.map { it.id }.toSet()
        }.getOrDefault(emptySet())
    }

    // ---------- ctx 与前台身份 ----------

    fun foregroundPackage(): String = resolveForegroundOf(settledWindows()).packageName
    fun foregroundActivity(): String = resolveForegroundOf(settledWindows()).activityName

    fun keyboardState(): JSONObject {
        val ime = windows.firstOrNull { it.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD }
        val b = Rect().also { ime?.getBoundsInScreen(it) }
        return JSONObject().put("visible", ime != null).put("height", if (ime != null) b.height() else 0)
    }

    fun ctx(caps: List<String>): JSONObject {
        val currentWindows = settledWindows()
        val appSlices = appWindowSlices(currentWindows)
        val topology = classifyWindowTopology(appSlices)
        val fg = resolveForegroundOf(currentWindows, appSlices, topology)
        return JSONObject()
            .put("app", fg.packageName).put("activity", fg.activityName)
            .put("foreground_known", fg.known).put("foreground_reason", fg.reason.name.lowercase())
            .put("foreground_identity_source", A11yDiagnosticsFormatter.identitySourceName(fg))
            .put("window_topology", topology.wireName)
            .put("revision", revision).put("keyboard", keyboardState())
            .put("screen", "on").put("caps", JSONArray(caps))
    }

    fun foregroundDiagnostics(): JSONObject {
        val currentWindows = windows
        val appSlices = appWindowSlices(currentWindows)
        val topology = classifyWindowTopology(appSlices)
        return A11yDiagnosticsFormatter.buildForegroundDiagnosticsJson(
            currentWindows, applicationWindow(currentWindows), topology,
            resolveForegroundOf(currentWindows, appSlices, topology),
            foregroundWindowTracker.current(), foregroundWindowTracker.recentEvents(), revision,
        )
    }

    fun paneForBounds(bounds: Rect?): String? {
        bounds ?: return null
        val slices = appWindowSlices()
        if (classifyWindowTopology(slices) != WindowTopology.SAME_APP_MULTI) return null
        val slice = matchSliceForPoint(slices, bounds.centerX(), bounds.centerY()) ?: return null
        return assignWindowPanes(slices)[slice.windowId]
    }

    internal fun paneRegionBounds(pane: String?): Rect {
        if (!pane.isNullOrBlank()) {
            val slices = appWindowSlices()
            if (classifyWindowTopology(slices) == WindowTopology.SAME_APP_MULTI) {
                val paneMap = assignWindowPanes(slices)
                slices.firstOrNull { paneMap[it.windowId] == pane }
                    ?.let { return Rect(it.left, it.top, it.right, it.bottom) }
            }
        }
        val m = resources.displayMetrics
        return Rect(0, 0, m.widthPixels, m.heightPixels)
    }

    /** 只读读取当前缓存快照内的目标会话标题，不刷新或作废既有 ref。 */
    internal fun currentSnapshotTitle(pane: String?): ConversationTitleObservation? {
        val currentWindows = windows
        val blocking = hasBlockingOverlay(exposedWindows(currentWindows), applicationWindow(currentWindows)?.id)
        val region = paneRegionBounds(pane)
        val elements = refs.currentEntries().mapNotNull { (_, e) ->
            if (!pane.isNullOrBlank() && e.pane.isNotBlank() && e.pane != pane && e.pane != "full") return@mapNotNull null
            ConversationTitleElement(
                e.label.ifEmpty { e.text }, e.desc, e.source, e.confidence,
                e.bounds.left, e.bounds.top, e.bounds.right, e.bounds.bottom,
            )
        }
        return ConversationTitlePolicy.readTitle(elements, region.left, region.top, region.width(), region.height(), blocking)
    }

    private fun appWindowSlices(currentWindows: List<AccessibilityWindowInfo> = windows): List<AppWindowSlice> =
        currentWindows.mapNotNull { w ->
            if (w.type != AccessibilityWindowInfo.TYPE_APPLICATION) return@mapNotNull null
            val b = Rect().also(w::getBoundsInScreen)
            val pkg = runCatching { w.root?.packageName?.toString() }.getOrNull()
            AppWindowSlice(w.id, pkg, b.left, b.top, b.right, b.bottom).takeIf { it.hasPositiveArea }
        }

    private fun resolveForegroundOf(
        currentWindows: List<AccessibilityWindowInfo>,
        appSlices: List<AppWindowSlice> = appWindowSlices(currentWindows),
        topology: WindowTopology = classifyWindowTopology(appSlices),
    ): ResolvedForeground {
        if (topology == WindowTopology.CROSS_OR_UNKNOWN_MULTI) {
            return ResolvedForeground(false, "", "", ForegroundUnknownReason.CROSS_APP_MULTI_WINDOW)
        }
        val curWin = applicationWindow(currentWindows)
        val rootPkg = appSlices.firstOrNull { it.windowId == curWin?.id }?.rootPackage
        if (curWin != null && !rootPkg.isNullOrEmpty()) {
            val fgWins = foregroundWindows(currentWindows)
            val bootstrapped = foregroundWindowTracker.bootstrapFromWindow(curWin.id, rootPkg, fgWins)
            if (!bootstrapped && topology == WindowTopology.SAME_APP_MULTI) {
                foregroundWindowTracker.continueSamePackageWindow(
                    curWin.id, rootPkg, fgWins.filter { w -> appSlices.any { it.windowId == w.id } },
                )
            }
        }
        return resolveForeground(foregroundWindowTracker.current(), curWin?.id, rootPkg)
    }

    private fun foregroundWindows(source: List<AccessibilityWindowInfo> = windows): List<ForegroundWindow> =
        source.map { w ->
            ForegroundWindow(
                w.id,
                when (w.type) {
                    AccessibilityWindowInfo.TYPE_APPLICATION -> ForegroundWindowType.APPLICATION
                    AccessibilityWindowInfo.TYPE_INPUT_METHOD -> ForegroundWindowType.INPUT_METHOD
                    else -> ForegroundWindowType.OTHER
                },
                w.isActive, w.isFocused,
            )
        }

    /** 覆盖确认卡收起后系统重激活 App 窗口的瞬态帧（仅无活动应用窗时有限重读，不放宽判据）。 */
    private fun settledWindows(): List<AccessibilityWindowInfo> {
        var cur = windows
        var attempts = 1
        while (applicationWindow(cur) == null && attempts < FOREGROUND_SETTLE_ATTEMPTS) {
            SystemClock.sleep(FOREGROUND_SETTLE_INTERVAL_MS)
            attempts++
            cur = windows
        }
        return cur
    }

    private fun applicationWindow(currentWindows: List<AccessibilityWindowInfo> = windows): AccessibilityWindowInfo? =
        currentWindows.firstOrNull { it.type == AccessibilityWindowInfo.TYPE_APPLICATION && it.isActive }
            ?: currentWindows.firstOrNull { it.type == AccessibilityWindowInfo.TYPE_APPLICATION && it.isFocused }

    private fun exposedWindows(currentWindows: List<AccessibilityWindowInfo> = windows): List<AccessibilityWindowInfo> =
        currentWindows.filter { w ->
            shouldExposeWindow(
                w.type, AccessibilityWindowInfo.TYPE_APPLICATION, AccessibilityWindowInfo.TYPE_INPUT_METHOD,
                runCatching { w.root?.packageName?.toString() }.getOrNull(), packageName, ConfirmOverlay.isAwaitingDecision,
            )
        }

    internal fun rejectWhileConfirming() {
        if (ConfirmOverlay.isAwaitingDecision) throw GatewayError(
            ErrorCode.E_BLOCKED, "真人确认卡显示期间拒绝 agent UI 动作",
            channel = "safety", fallback = "等待真人完成本次允许或拒绝决定",
        )
    }

    internal fun readAtomicWindowState(): AtomicWindowState {
        settledWindows()
        val before = rev.get()
        val curWins = windows
        val appWin = applicationWindow(curWins)
        val resolved = resolveForegroundOf(curWins)
        val blocking = hasBlockingOverlay(exposedWindows(curWins), appWin?.id)
        val imeVis = curWins.any { it.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD }
        val after = rev.get()
        return AtomicWindowState(
            revision = if (before == after) after else Long.MIN_VALUE,
            foregroundKnown = resolved.known,
            windowId = if (resolved.known) appWin?.id ?: -1 else -1,
            packageName = resolved.packageName,
            blockingOverlay = blocking,
            imeVisible = imeVis,
        )
    }

    internal fun hasBlockingOverlayNow(): Boolean = hasBlockingOverlay(exposedWindows())

    private fun hasBlockingOverlay(
        exposed: List<AccessibilityWindowInfo>,
        primaryId: Int? = applicationWindow()?.id,
    ): Boolean {
        val m = resources.displayMetrics
        val w = m.widthPixels
        val h = m.heightPixels
        if (w <= 0 || h <= 0) return true
        val titleBand = Rect((w * 0.25).toInt(), (h * 0.04).toInt(), (w * 0.75).toInt(), (h * 0.22).toInt())
        val probeBand = Rect((w * 0.24).toInt(), (h * 0.84).toInt(), (w * 0.76).toInt(), (h * 0.94).toInt())
        val primaryBounds = primaryId?.let { id ->
            exposed.firstOrNull { it.id == id }?.let { Rect().also(it::getBoundsInScreen) }
                ?.takeIf { it.width() > 0 && it.height() > 0 }
        }
        return exposed.any { win ->
            if (win.id == primaryId || win.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD ||
                win.type == AccessibilityWindowInfo.TYPE_SYSTEM ||
                win.type == AccessibilityWindowInfo.TYPE_SPLIT_SCREEN_DIVIDER
            ) return@any false
            val b = Rect().also(win::getBoundsInScreen)
            if (b.width() <= 0 || b.height() <= 0) return@any false
            if (win.type == AccessibilityWindowInfo.TYPE_APPLICATION && primaryBounds != null && !Rect.intersects(primaryBounds, b)) {
                return@any false
            }
            Rect.intersects(b, titleBand) || Rect.intersects(b, probeBand)
        }
    }

    internal fun systemBottomInset(): Int {
        val m = resources.displayMetrics
        val w = m.widthPixels
        val h = m.heightPixels
        return windows.asSequence()
            .filter { it.type != AccessibilityWindowInfo.TYPE_APPLICATION && it.type != AccessibilityWindowInfo.TYPE_INPUT_METHOD }
            .map { Rect().also(it::getBoundsInScreen) }
            .filter { it.bottom == h && it.width() >= (w * 0.8).toInt() }
            .map { h - it.top }.filter { it in 0..(h * 0.20).toInt() }
            .maxOrNull() ?: 0
    }

    // ---------- snapshot / find / screenTexts ----------

    @Synchronized
    fun snapshot(scope: String, maxElements: Int = 200): JSONObject {
        val settled = settleSnapshotWindows({ windows }, ::appWindowSlices, SystemClock::sleep)
        val currentWindows = settled.windows
        val appSlices = settled.slices
        val topology = settled.topology
        val paneByWinId = assignWindowPanes(appSlices)
        lastSnapshotRev = revision
        val refBatch = refs.beginSnapshot(lastSnapshotRev)
        val elements = JSONArray()
        val jsonByRef = HashMap<String, JSONObject>()
        val cap = if (scope == "full") 500 else 80
        val perAppWinCap = appWindowElementCap(topology, appSlices.size, maxElements)
        val fgWinId = applicationWindow(currentWindows)?.id ?: -1
        var fgCount = 0
        val fgCountByWin = HashMap<Int, Int>()
        var count = 0
        var truncated = false

        fun visitWindow(root: AccessibilityNodeInfo, inFgWin: Boolean, windowId: Int, pane: String, winCap: Int) {
            if (count >= maxElements && truncated) return
            var winCount = 0
            var winTruncated = false
            fun visit(node: AccessibilityNodeInfo, depth: Int) {
                if (depth > 60 || winTruncated) return
                val text = node.text?.toString().orEmpty()
                val desc = node.contentDescription?.toString().orEmpty()
                val include = node.isClickable || node.isLongClickable || node.isEditable ||
                    node.isScrollable || node.isCheckable || text.isNotEmpty() || desc.isNotEmpty()
                if (include && node.isVisibleToUser) {
                    if (winCount >= winCap || count >= maxElements) { winTruncated = true; truncated = true; return }
                    count++; winCount++
                    val b = Rect().also(node::getBoundsInScreen)
                    val effectiveLabel = SubtreeLabelPolicy.aggregate(node).ifEmpty { text }
                    val ref = refs.bind(
                        refBatch, UiRefSource.A11Y, count,
                        RefEntry(node, text, effectiveLabel, desc, b, lastSnapshotRev, "a11y", windowId, pane),
                    )
                    if (inFgWin) { fgCount++; fgCountByWin[windowId] = (fgCountByWin[windowId] ?: 0) + 1 }
                    val json = JSONObject()
                        .put("ref", ref).put("role", A11yDiagnosticsFormatter.roleOf(node))
                        .put("text", effectiveLabel.take(cap)).put("desc", desc.take(cap))
                        .put("bounds", JSONArray(listOf(b.left, b.top, b.right, b.bottom)))
                        .put("flags", A11yDiagnosticsFormatter.flagsOf(node)).put("source", "a11y")
                        .put("window_id", windowId).put("pane", pane)
                    jsonByRef[ref] = json
                    elements.put(json)
                }
                for (i in 0 until node.childCount) {
                    if (winTruncated) return
                    node.getChild(i)?.let { visit(it, depth + 1) }
                }
            }
            visit(root, 0)
        }

        val ws = exposedWindows(currentWindows)
        for (w in ws) {
            val isApp = w.type == AccessibilityWindowInfo.TYPE_APPLICATION
            val inFg = w.id == fgWinId || (topology == WindowTopology.SAME_APP_MULTI && isApp)
            w.root?.let { visitWindow(it, inFg, w.id, paneByWinId[w.id] ?: "full", if (isApp) perAppWinCap else maxElements) }
        }
        if (count == 0) {
            rootInActiveWindow?.takeUnless { it.packageName?.toString() == packageName && it.windowId != fgWinId }?.let { root ->
                visitWindow(root, true, root.windowId, paneByWinId[root.windowId] ?: "full", maxElements)
            }
        }

        var fusion = "none"
        var fusionNote: String? = null
        var usedVisionGen = freshVisionSession.current()?.generation ?: 0L
        var usedCaptureRev = freshVisionSession.current()?.revision ?: lastSnapshotRev
        val sparseSlices = if (topology == WindowTopology.SAME_APP_MULTI) {
            val sparseIds = sparseWindowIds(appSlices, fgCountByWin, FUSE_FG_THRESHOLD)
            appSlices.filter { it.windowId in sparseIds }
        } else emptyList()
        val needOcr = if (topology == WindowTopology.SAME_APP_MULTI) sparseSlices.isNotEmpty() else fgCount < FUSE_FG_THRESHOLD

        if (needOcr && count < maxElements && !ConfirmOverlay.isAwaitingDecision) {
            try {
                val shot = ocrCoordinator.ocrScreen(topology, sparseSlices)
                usedVisionGen = shot.generation
                usedCaptureRev = shot.revision
                var ocrIdx = 0
                for (line in shot.lines) {
                    val hosts = refs.currentEntries().mapNotNull { (ref, e) ->
                        if (e.node != null) FusionHost(ref, e.bounds.toIntRect(), e.label, e.desc, e.source) else null
                    }
                    when (val d = OcrFusionPolicy.decide(line.bounds.toIntRect(), line.text, hosts, OcrEngine::norm)) {
                        is FusionDecision.Fuse -> {
                            val he = checkNotNull(refs.current(d.hostRef))
                            val conf = ocrCoordinator.conf2(line.conf)
                            check(refs.replace(d.hostRef, he.copy(label = line.text, source = "fused", confidence = conf)))
                            jsonByRef[d.hostRef]?.put("text", line.text.take(cap))?.put("source", "fused")?.put("confidence", conf)
                            continue
                        }
                        FusionDecision.DropDuplicate -> continue
                        FusionDecision.Standalone -> Unit
                    }
                    if (count >= maxElements) { truncated = true; break }
                    count++; ocrIdx++
                    val b = Rect(line.bounds)
                    val slice = matchSliceForPoint(appSlices, b.centerX(), b.centerY())
                    val ocrWinId = slice?.windowId ?: -1
                    val ocrPane = slice?.let { paneByWinId[it.windowId] } ?: "full"
                    val conf = ocrCoordinator.conf2(line.conf)
                    val ref = refs.bind(
                        refBatch, UiRefSource.OCR, ocrIdx,
                        RefEntry(null, "", line.text, "", b, lastSnapshotRev, "ocr", ocrWinId, ocrPane, conf),
                    )
                    elements.put(
                        JSONObject().put("ref", ref).put("role", "text").put("text", line.text.take(cap)).put("desc", "")
                            .put("bounds", JSONArray(listOf(b.left, b.top, b.right, b.bottom))).put("flags", "")
                            .put("source", "ocr").put("window_id", ocrWinId).put("pane", ocrPane).put("confidence", conf),
                    )
                }
                fusion = "ocr"
            } catch (e: Exception) {
                fusionNote = "OCR 融合失败，降级纯 a11y：${e.message}"
                Log.w(TAG, "ocr fuse failed", e)
            }
        }

        return JSONObject()
            .put("revision", lastSnapshotRev).put("count", count).put("truncated", truncated)
            .put("tree_empty", count == 0).put("fg_elements", fgCount).put("fusion", fusion)
            .put("vision_generation", usedVisionGen).put("capture_revision", usedCaptureRev)
            .put("foreground_window_id", fgWinId).put("window_topology", topology.wireName)
            .put("blocking_overlay", hasBlockingOverlay(ws, fgWinId.takeIf { it >= 0 }))
            .put("ime_visible", windows.any { it.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD })
            .put("system_bottom_inset", systemBottomInset()).put("elements", elements)
            .apply { fusionNote?.let { put("note", it) } }
    }

    @Synchronized
    internal fun forceFreshVision(scope: String = "interactive", maxElements: Int = 400): JSONObject {
        ocrCoordinator.forceFreshOcrOnce = true
        return try {
            freshVisionSession.withFreshCapture { snapshot(scope, maxElements) }
        } finally {
            ocrCoordinator.forceFreshOcrOnce = false
        }
    }

    fun find(text: String?, role: String?, desc: String?): JSONArray {
        val arr = snapshot("interactive", maxElements = 400).getJSONArray("elements")
        return JSONArray().apply {
            for (i in 0 until arr.length()) {
                val e = arr.getJSONObject(i)
                val et = e.getString("text")
                val ed = e.getString("desc")
                val tOk = text.isNullOrEmpty() || et.contains(text) || ed.contains(text) ||
                    (e.optString("source") != "a11y" && OcrEngine.norm(et).contains(OcrEngine.norm(text)))
                if (tOk && (role.isNullOrEmpty() || e.getString("role") == role) && (desc.isNullOrEmpty() || ed.contains(desc))) {
                    put(e)
                }
            }
        }
    }

    fun visibleTexts(withOcr: Boolean = false): List<String> {
        val out = ArrayList<String>()
        fun visit(node: AccessibilityNodeInfo, depth: Int) {
            if (depth > 60 || out.size > 300) return
            node.text?.toString()?.takeIf(String::isNotEmpty)?.let(out::add)
            node.contentDescription?.toString()?.takeIf(String::isNotEmpty)?.let(out::add)
            for (i in 0 until node.childCount) node.getChild(i)?.let { visit(it, depth + 1) }
        }
        exposedWindows().forEach { w -> w.root?.let { visit(it, 0) } }
        if (withOcr && !ConfirmOverlay.isAwaitingDecision) {
            val (topology, sparseSlices) = sparseWindowAssessment().let { it.first to it.second }
            val targets = if (topology == WindowTopology.SAME_APP_MULTI && sparseSlices.isEmpty()) appWindowSlices() else sparseSlices
            runCatching { ocrCoordinator.ocrScreen(topology, targets) }
                .onSuccess { shot -> lastVisionSenseError = null; shot.lines.forEach { out.add(it.text) } }
                .onFailure { lastVisionSenseError = "${it.javaClass.simpleName}: ${it.message.orEmpty().take(80)}" }
        }
        return out
    }

    /** 屏上全部文本：非稀疏纯 a11y 时清零前序瞬态视觉失败，避免 wait_for 误归因 vision_error。 */
    fun screenTexts(): List<String> {
        val sparse = sparseWindowAssessment().third
        if (!sparse) lastVisionSenseError = null
        return visibleTexts(withOcr = sparse)
    }

    private fun countSignalNodes(root: AccessibilityNodeInfo, limit: Int): Int {
        var n = 0
        fun visit(node: AccessibilityNodeInfo, depth: Int) {
            if (depth > 60 || n >= limit) return
            val sig = node.isClickable || node.isEditable || node.isScrollable ||
                !node.text.isNullOrEmpty() || !node.contentDescription.isNullOrEmpty()
            if (sig && node.isVisibleToUser) n++
            for (i in 0 until node.childCount) {
                if (n >= limit) return
                node.getChild(i)?.let { visit(it, depth + 1) }
            }
        }
        visit(root, 0)
        return n
    }

    private fun sparseWindowAssessment(): Triple<WindowTopology, List<AppWindowSlice>, Boolean> {
        val curWins = windows
        val slices = appWindowSlices(curWins)
        val topology = classifyWindowTopology(slices)
        if (topology == WindowTopology.SAME_APP_MULTI) {
            val counts = HashMap<Int, Int>()
            for (w in curWins) if (w.type == AccessibilityWindowInfo.TYPE_APPLICATION) {
                w.root?.let { counts[w.id] = countSignalNodes(it, FUSE_FG_THRESHOLD) }
            }
            val sparseIds = sparseWindowIds(slices, counts, FUSE_FG_THRESHOLD)
            val sparseSlices = slices.filter { it.windowId in sparseIds }
            return Triple(topology, sparseSlices, sparseSlices.isNotEmpty())
        }
        val winId = applicationWindow(curWins)?.id ?: -1
        val root = curWins.firstOrNull { it.id == winId }?.root ?: rootInActiveWindow
        val sparse = root == null || countSignalNodes(root, FUSE_FG_THRESHOLD) < FUSE_FG_THRESHOLD
        return Triple(topology, emptyList(), sparse)
    }

    // ---------- ref 解析、手势与动作 ----------

    data class Target(
        val node: AccessibilityNodeInfo?,
        val text: String,
        val desc: String,
        val bounds: Rect,
        val source: String = "a11y",
        val windowId: Int = -1,
        val pane: String = "full",
        val usedExactNavFallback: Boolean = false,
    )

    internal data class CachedRefSummary(
        val isOcrOnly: Boolean,
        val label: String,
        val desc: String,
        val bounds: Rect,
        val source: String,
        val pane: String,
    )

    @Synchronized
    internal fun peekCachedRef(ref: String): CachedRefSummary? {
        val e = refs.lookup(ref).takeIf { it.state == UiRefLookupState.CURRENT }?.value ?: return null
        if (e.snapRev != lastSnapshotRev) return null
        return CachedRefSummary(e.node == null && e.source == "ocr", e.label, e.desc, Rect(e.bounds), e.source, e.pane)
    }

    @Synchronized
    fun resolve(
        ref: String,
        allowExactNavFallback: Boolean = false,
        hasProtectedKeyword: (String) -> Boolean = { true },
    ): Target {
        rejectWhileConfirming()
        val lookup = refs.lookup(ref)
        val e = when (lookup.state) {
            UiRefLookupState.CURRENT -> checkNotNull(lookup.value)
            UiRefLookupState.STALE -> throw GatewayError(
                ErrorCode.E_STALE_REF, "ref $ref 来自旧 snapshot，拒绝重新绑定",
                channel = "a11y", fallback = "先 ui_snapshot 再按新 ref 操作",
            )
            UiRefLookupState.MISSING -> throw GatewayError(
                ErrorCode.E_NOT_FOUND, "ref $ref 不存在",
                channel = "a11y", fallback = "先 ui_snapshot 再按新 ref 操作",
            )
        }
        if (e.snapRev != lastSnapshotRev) throw GatewayError(
            ErrorCode.E_STALE_REF, "ref $ref 不属于当前 snapshot revision",
            channel = "a11y", retryable = true, fallback = "先 ui_snapshot 再按新 ref 操作",
        )
        if (e.node == null) return resolveOcr(ref, e, allowExactNavFallback, hasProtectedKeyword)
        if (!e.node.refresh()) throw GatewayError(
            ErrorCode.E_STALE_REF, "ref $ref 的节点已失效（页面已变化）",
            channel = "a11y", fallback = "先 ui_snapshot 再按新 ref 操作",
        )
        val nowText = e.node.text?.toString().orEmpty()
        val nowDesc = e.node.contentDescription?.toString().orEmpty()
        if (e.text.isNotEmpty() && nowText != e.text) throw GatewayError(
            ErrorCode.E_STALE_REF, "ref $ref 文本已从「${e.text.take(30)}」变为「${nowText.take(30)}」，拒绝操作",
            channel = "a11y", fallback = "先 ui_snapshot 确认目标再操作",
        )
        if (e.source == "a11y" && e.text.isBlank() && e.desc.isBlank() && e.label.isNotEmpty()) {
            val nowAgg = if (nowText.isBlank() && nowDesc.isBlank()) SubtreeLabelPolicy.aggregate(e.node) else nowText
            if (nowAgg != e.label) throw GatewayError(
                ErrorCode.E_STALE_REF, "ref $ref 子树聚合标签已从「${e.label.take(30)}」变为「${nowAgg.take(30)}」，拒绝操作",
                channel = "a11y", fallback = "先 ui_snapshot 确认目标再操作",
            )
        }
        return Target(e.node, nowText.ifEmpty { e.label }, nowDesc, Rect().also(e.node::getBoundsInScreen), e.source, e.windowId, e.pane)
    }

    private fun resolveOcr(
        ref: String,
        e: RefEntry,
        allowExactNavFallback: Boolean = false,
        hasProtectedKeyword: (String) -> Boolean = { true },
    ): Target {
        val m = e.bounds.height().coerceAtLeast(24)
        val full = captureBitmapRetry()
        val wantW = (e.bounds.width() + m * 6).coerceAtLeast(620)
        val wantH = (e.bounds.height() + m * 3).coerceAtLeast(220)
        val crop = Rect(
            (e.bounds.centerX() - wantW / 2).coerceAtLeast(0), (e.bounds.centerY() - wantH / 2).coerceAtLeast(0),
            (e.bounds.centerX() + wantW / 2).coerceAtMost(full.width), (e.bounds.centerY() + wantH / 2).coerceAtMost(full.height),
        )
        if (crop.width() <= 0 || crop.height() <= 0) throw GatewayError(
            ErrorCode.E_STALE_REF, "OCR ref $ref 的区域已出屏", channel = "vision", fallback = "ui_snapshot 重新定位",
        )
        val piece = Bitmap.createBitmap(full, crop.left, crop.top, crop.width(), crop.height())
        fun recognizeCandidates(bmp: Bitmap, minConf: Float): List<OcrCandidateLine> =
            OcrEngine.recognize(bmp, minConf).map { OcrCandidateLine(it.text, it.conf, it.bounds.toIntRect()) }

        val exactNavConfig = if (allowExactNavFallback && e.source == "ocr" && isExactNavLabelEligible(e.label)) {
            ExactNavFallbackConfig(e.label, e.bounds.toIntRect(), crop.left, crop.top, OcrEngine.MIN_CONF, hasProtectedKeyword)
        } else null
        val outcome = try {
            resolveOcrWithSmallTextUpsample(
                wantNorm = OcrEngine.norm(e.label),
                expectedCenterXInPiece = e.bounds.centerX() - crop.left,
                expectedCenterYInPiece = e.bounds.centerY() - crop.top,
                expectedHeightPx = e.bounds.height(),
                pieceWidth = piece.width,
                pieceHeight = piece.height,
                recognize1x = { recognizeCandidates(piece, MIN_ACTION_OCR_CONFIDENCE) },
                recognize2x = {
                    val scaled = Bitmap.createScaledBitmap(piece, piece.width * 2, piece.height * 2, true)
                    try { recognizeCandidates(scaled, MIN_ACTION_OCR_CONFIDENCE) }
                    finally { if (scaled !== piece && !scaled.isRecycled) scaled.recycle() }
                },
                exactNavConfig = exactNavConfig,
                recognize1xExactNav = exactNavConfig?.let { { recognizeCandidates(piece, OcrEngine.MIN_CONF) } },
            )
        } finally {
            if (!piece.isRecycled) piece.recycle()
        }
        val hit = outcome.hit ?: throw GatewayError(
            ErrorCode.E_STALE_REF,
            "OCR 目标「${e.label.take(30)}」二次校验未命中（页面可能已变化；邻域实读:「${outcome.observedLines.joinToString(" / ") { it.text }.take(60)}」）",
            channel = "vision", fallback = "ui_snapshot 重新定位后再操作",
        )
        if (refs.current(ref) !== e) throw GatewayError(
            ErrorCode.E_STALE_REF, "OCR ref $ref 已被新 snapshot 取代", channel = "vision", fallback = "ui_snapshot 重新定位",
        )
        val b = Rect(hit.box.left, hit.box.top, hit.box.right, hit.box.bottom).apply { offset(crop.left, crop.top) }
        return Target(null, e.label, e.desc, b, "ocr", e.windowId, e.pane, outcome.usedExactNavFallback)
    }

    fun perform(target: Target, action: String, params: JSONObject): JSONObject {
        rejectWhileConfirming()
        val node = target.node
        if (node == null) {
            val ok = when (action) {
                "click" -> tapGesture(target.bounds.exactCenterX(), target.bounds.exactCenterY())
                "long_click" -> tapGesture(target.bounds.exactCenterX(), target.bounds.exactCenterY(), 700L)
                "scroll" -> gestureScroll(params.optString("direction", "forward") != "backward")
                else -> throw GatewayError(
                    ErrorCode.E_INVALID_ARG, "OCR 元素仅支持 click/long_click/scroll（无 a11y 节点通道）",
                    fallback = "输入用 type_text(ref=本元素)；其余动作先 ui_snapshot 找 a11y 元素",
                )
            }
            if (!ok) throw GatewayError(
                ErrorCode.E_VERIFY_FAIL, "坐标手势 $action 派发失败", channel = "vision", retryable = true,
                fallback = "重试一次；仍失败 screen_capture(reason=layout_changed) 复核",
            )
            return JSONObject().put("done", true).put("revision_after", revision)
        }
        val ok = when (action) {
            "click" -> clickNode(node, target.bounds)
            "long_click" -> node.performAction(AccessibilityNodeInfo.ACTION_LONG_CLICK)
            "focus" -> node.performAction(AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS)
            "scroll" -> {
                val act = if (params.optString("direction", "forward") == "backward") {
                    AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD
                } else AccessibilityNodeInfo.ACTION_SCROLL_FORWARD
                findAncestor(node, 8) { it.isScrollable }.performAction(act)
            }
            "set_text" -> node.performAction(
                AccessibilityNodeInfo.ACTION_SET_TEXT,
                Bundle().apply { putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, params.optString("text")) },
            )
            "dismiss" -> node.performAction(AccessibilityNodeInfo.ACTION_DISMISS)
            else -> throw GatewayError(ErrorCode.E_INVALID_ARG, "未知 action: $action")
        }
        if (!ok) throw GatewayError(
            ErrorCode.E_VERIFY_FAIL, "动作 $action 执行返回 false（节点可能不响应该动作）",
            channel = "a11y", retryable = true, fallback = "换目标 ref（如可点击父节点）或 ui_snapshot 重看",
        )
        return JSONObject().put("done", true).put("revision_after", revision)
    }

    private fun clickNode(node: AccessibilityNodeInfo, bounds: Rect): Boolean {
        if (node.isCheckable) {
            val x = if (bounds.width() > bounds.height() * 2) bounds.right - bounds.height() / 2f else bounds.exactCenterX()
            return tapGesture(x, bounds.exactCenterY())
        }
        return findAncestor(node, 5) { it.isClickable }.performAction(AccessibilityNodeInfo.ACTION_CLICK)
    }

    private fun findAncestor(node: AccessibilityNodeInfo, maxHops: Int, pred: (AccessibilityNodeInfo) -> Boolean): AccessibilityNodeInfo {
        var n: AccessibilityNodeInfo? = node
        repeat(maxHops) {
            val cur = n ?: return node
            if (pred(cur)) return cur
            n = cur.parent
        }
        return node
    }

    internal fun tapGesture(cx: Float, cy: Float, durationMs: Long = 60L, preDispatch: () -> Unit = {}): Boolean =
        dispatchStroke(Path().apply { moveTo(cx, cy) }, durationMs, preDispatch)

    fun gestureScroll(forward: Boolean): Boolean {
        val winId = applicationWindow()?.id ?: -1
        val b = windows.firstOrNull { it.id == winId }?.let { Rect().also(it::getBoundsInScreen) }
            ?: Rect(0, 0, resources.displayMetrics.widthPixels, resources.displayMetrics.heightPixels)
        val y1 = b.top + b.height() * (if (forward) 0.62f else 0.38f)
        val y2 = b.top + b.height() * (if (forward) 0.38f else 0.62f)
        return dispatchStroke(Path().apply { moveTo(b.exactCenterX(), y1); lineTo(b.exactCenterX(), y2) }, 400L)
    }

    private fun dispatchStroke(path: Path, durationMs: Long, preDispatch: () -> Unit = {}): Boolean {
        val gesture = GestureDescription.Builder().addStroke(GestureDescription.StrokeDescription(path, 0L, durationMs)).build()
        val done = CompletableFuture<Boolean>()
        preDispatch()
        val dispatched = dispatchGesture(gesture, object : GestureResultCallback() {
            override fun onCompleted(d: GestureDescription?) { done.complete(true) }
            override fun onCancelled(d: GestureDescription?) { done.complete(false) }
        }, null)
        if (!dispatched) return false
        return runCatching { done.get(2, TimeUnit.SECONDS) }.getOrDefault(false)
            .also { if (it) ocrCoordinator.invalidateCache() }
    }

    fun focusedEditable(): AccessibilityNodeInfo? = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)

    fun globalKey(key: String): Boolean = when (key) {
        "back" -> performGlobalAction(GLOBAL_ACTION_BACK)
        "home" -> performGlobalAction(GLOBAL_ACTION_HOME)
        "recents" -> performGlobalAction(GLOBAL_ACTION_RECENTS)
        "notifications" -> performGlobalAction(GLOBAL_ACTION_NOTIFICATIONS)
        else -> throw GatewayError(ErrorCode.E_INVALID_ARG, "未知按键: $key（enter/del 走 IME 通道）")
    }

    // ---------- wait_for ----------

    fun waitFor(condition: String, args: JSONObject, timeoutMs: Long): JSONObject {
        val start = SystemClock.elapsedRealtime()
        var lastRev = revision
        var quietSince = start
        lastVisionSenseError = null
        while (SystemClock.elapsedRealtime() - start < timeoutMs) {
            val met = when (condition) {
                "text_appears" -> textOnScreen(args.optString("text"))
                "text_gone" -> !textOnScreen(args.optString("text"))
                "app_foreground" -> foregroundPackage() == args.optString("package")
                "keyboard_shown" -> keyboardState().getBoolean("visible")
                "keyboard_hidden" -> !keyboardState().getBoolean("visible")
                "idle" -> {
                    val now = SystemClock.elapsedRealtime()
                    if (revision != lastRev) { lastRev = revision; quietSince = now }
                    now - quietSince >= args.optLong("quiet_ms", 800)
                }
                else -> throw GatewayError(ErrorCode.E_INVALID_ARG, "未知条件: $condition")
            }
            if (met) return JSONObject().put("met", true).put("elapsed_ms", SystemClock.elapsedRealtime() - start).put("revision", revision)
            SystemClock.sleep(250)
        }
        val visionError = lastVisionSenseError
        throw GatewayError(
            ErrorCode.E_TIMEOUT,
            "wait_for($condition) 超时 ${timeoutMs}ms" + (visionError?.let { "；期间视觉通道失败（$it），本次很可能不是'没出现'而是'看不见'" } ?: ""),
            channel = "a11y", retryable = false,
            fallback = if (visionError != null) "先 screen_capture(reason=low_confidence) 确认视觉通道，再决定是否重等" else "ui_snapshot 看当前实况再决策",
            extra = JSONObject().put("condition", condition).put("timeout_kind", if (visionError != null) "vision_error" else "condition_timeout"),
        )
    }

    private fun textOnScreen(t: String): Boolean {
        if (t.isEmpty()) return false
        val texts = screenTexts()
        if (texts.any { it.contains(t) }) return true
        val want = OcrEngine.norm(t)
        return want.isNotEmpty() && texts.any { OcrEngine.norm(it).contains(want) }
    }

    // ---------- 截图与 OCR 读回入口 ----------

    fun captureBitmap(): Bitmap {
        val fut = CompletableFuture<Bitmap>()
        takeScreenshot(Display.DEFAULT_DISPLAY, shotExecutor, object : TakeScreenshotCallback {
            override fun onSuccess(result: ScreenshotResult) {
                val hw = result.hardwareBuffer
                val bmp = Bitmap.wrapHardwareBuffer(hw, result.colorSpace)?.copy(Bitmap.Config.ARGB_8888, false)
                hw.close()
                if (bmp == null) fut.completeExceptionally(GatewayError(ErrorCode.E_INTERNAL, "截图 buffer 转换失败", channel = "a11y"))
                else fut.complete(bmp)
            }

            override fun onFailure(errorCode: Int) {
                val e = if (errorCode == ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT) {
                    GatewayError(ErrorCode.E_RATE_LIMITED, "截图节流中", channel = "a11y", retryable = true, fallback = "等 1–2s 再试（冷却窗口以 Spike S4 实测为准）")
                } else GatewayError(ErrorCode.E_INTERNAL, "takeScreenshot 失败 code=$errorCode", channel = "a11y")
                fut.completeExceptionally(e)
            }
        })
        return try {
            fut.get(6, TimeUnit.SECONDS)
        } catch (e: ExecutionException) {
            throw e.cause as? GatewayError ?: GatewayError(ErrorCode.E_INTERNAL, e.cause?.message ?: "截图失败", channel = "a11y")
        } catch (_: TimeoutException) {
            throw GatewayError(ErrorCode.E_TIMEOUT, "截图 6s 无回调", channel = "a11y")
        }
    }

    private fun captureBitmapRetry(): Bitmap = try {
        captureBitmap()
    } catch (e: GatewayError) {
        if (e.code != ErrorCode.E_RATE_LIMITED) throw e
        SystemClock.sleep(900)
        captureBitmap()
    }

    internal data class InputBarReadback(
        val text: String?, val region: Rect,
        val screenWidth: Int, val screenHeight: Int,
        val metricsWidth: Int, val metricsHeight: Int,
        val bottomInset: Int, val regionSource: String = "bottom_band", val pass: String? = null,
    )

    fun ocrReadRegion(bounds: Rect, expected: String? = null): String? = ocrCoordinator.ocrReadRegion(bounds, expected)
    internal fun ocrReadInputBarRegion(preferredBounds: Rect? = null, expected: String? = null): InputBarReadback =
        ocrCoordinator.ocrReadInputBarRegion(preferredBounds, expected)
    fun screenshotPngBase64(region: Rect?): JSONObject = ocrCoordinator.screenshotPngBase64(region)
}
