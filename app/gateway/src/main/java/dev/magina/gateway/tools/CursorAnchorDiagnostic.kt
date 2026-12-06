package dev.magina.gateway.tools

import android.content.ComponentName
import android.graphics.Rect
import android.os.Build
import android.os.Looper
import android.provider.Settings
import android.text.InputType
import android.view.accessibility.AccessibilityWindowInfo
import dev.magina.gateway.Gateway
import dev.magina.gateway.a11y.AppWindowSlice
import dev.magina.gateway.a11y.GatewayA11yService
import dev.magina.gateway.a11y.IntRect
import dev.magina.gateway.a11y.WindowTopology
import dev.magina.gateway.a11y.assignWindowPanes
import dev.magina.gateway.a11y.classifyWindowTopology
import dev.magina.gateway.core.FocusIdentity
import dev.magina.gateway.core.ensureTargetPackageAllowed
import dev.magina.gateway.ime.CursorAnchorProbeResult
import dev.magina.gateway.ime.CursorUpdateRequestMode
import dev.magina.gateway.ime.FloatRect
import dev.magina.gateway.ime.GatewayIme
import dev.magina.gateway.ime.ImeBridge
import dev.magina.gateway.ime.ImeEditorContract
import dev.magina.gateway.ime.ImeSessionIdentity
import dev.magina.gateway.ime.ScreenCursorAnchorGeometry
import dev.magina.gateway.ime.ScreenInsertionMarker
import dev.magina.gateway.ime.isPasswordInputType
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.ExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

internal data class VisibleAppWindow(
    val id: Int,
    val packageName: String?,
    val isActive: Boolean,
    val isFocused: Boolean,
    val bounds: IntRect,
)

internal sealed interface WindowAttributionOutcome {
    data class Attributed(
        val windowId: Int,
        val pane: String,
        val windowBounds: IntRect,
        val geometrySource: String,
        val samePackageWindowCount: Int,
        val totalAppWindowCount: Int,
    ) : WindowAttributionOutcome

    data class Rejected(
        val reason: String,
        val containingWindowIds: List<Int>,
        val overlappingWindowIds: List<Int>,
        val samePackageWindowCount: Int,
        val totalAppWindowCount: Int,
    ) : WindowAttributionOutcome
}

private sealed interface PrimitiveAttribution {
    data class Matched(val window: VisibleAppWindow) : PrimitiveAttribution
    data class Failed(val reason: String, val containingIds: List<Int>, val overlappingIds: List<Int>) : PrimitiveAttribution
}

internal fun attributeCursorAnchorToDisjointWindow(
    geometry: ScreenCursorAnchorGeometry,
    targetPkg: String,
    appWindows: List<VisibleAppWindow>,
): WindowAttributionOutcome {
    val positive = appWindows.filter { !it.bounds.isEmpty }
    val samePkg = positive.filter { it.packageName == targetPkg }
    val totalCount = positive.size
    val samePkgCount = samePkg.size
    fun reject(reason: String, containing: List<Int> = emptyList(), overlapping: List<Int> = emptyList()) =
        WindowAttributionOutcome.Rejected(reason, containing, overlapping, samePkgCount, totalCount)

    if (samePkg.isEmpty()) return reject("no_target_window")
    val foreign = positive.filter { it.packageName != targetPkg }
    if (foreign.isNotEmpty()) return reject("cross_app_or_unknown_window", overlapping = foreign.map { it.id })

    fun attributePrimitive(
        inside: (VisibleAppWindow) -> Boolean,
        overlaps: (VisibleAppWindow) -> Boolean,
    ): PrimitiveAttribution {
        val containing = samePkg.filter(inside)
        if (containing.isEmpty()) {
            val ov = positive.filter(overlaps)
            return PrimitiveAttribution.Failed(if (ov.size >= 2) "ambiguous_window_overlap" else "outside_windows", emptyList(), ov.map { it.id })
        }
        if (containing.size >= 2) {
            return PrimitiveAttribution.Failed("ambiguous_window_overlap", containing.map { it.id }, positive.filter(overlaps).map { it.id })
        }
        val winner = containing.single()
        val others = positive.filter { it.id != winner.id && overlaps(it) }
        return if (others.isNotEmpty()) {
            PrimitiveAttribution.Failed("ambiguous_window_overlap", listOf(winner.id), (listOf(winner.id) + others.map { it.id }).distinct())
        } else PrimitiveAttribution.Matched(winner)
    }

    // 矩形用开区间相交（允许零间隙平行视界），线段/点用闭区间相交（接缝线上光标一律判歧义）。
    fun attributeRect(r: FloatRect) = attributePrimitive(
        inside = { w -> r.left >= w.bounds.left && r.top >= w.bounds.top && r.right <= w.bounds.right && r.bottom <= w.bounds.bottom },
        overlaps = { w -> r.left < w.bounds.right && w.bounds.left < r.right && r.top < w.bounds.bottom && w.bounds.top < r.bottom },
    )

    fun attributeSegment(m: ScreenInsertionMarker): PrimitiveAttribution {
        val s = m.segmentBounds()
        val midX = (s.left + s.right) / 2f
        val midY = (s.top + s.bottom) / 2f
        return attributePrimitive(
            inside = { w ->
                s.left >= w.bounds.left && s.right <= w.bounds.right && s.top >= w.bounds.top && s.bottom <= w.bounds.bottom &&
                    midX < w.bounds.right && midY < w.bounds.bottom
            },
            overlaps = { w -> s.right >= w.bounds.left && s.left <= w.bounds.right && s.bottom >= w.bounds.top && s.top <= w.bounds.bottom },
        )
    }

    val checks = mutableListOf<Pair<String, PrimitiveAttribution>>()
    geometry.editorBounds?.let { checks += "editor_bounds" to attributeRect(it) }
    geometry.usableInsertionMarker?.let { checks += "insertion_marker" to attributeSegment(it) }
    if (geometry.visibleLineBounds.isNotEmpty()) {
        val res = geometry.visibleLineBounds.map(::attributeRect)
        val fail = res.filterIsInstance<PrimitiveAttribution.Failed>().firstOrNull()
        val lineAttr = fail ?: res.filterIsInstance<PrimitiveAttribution.Matched>().map { it.window }.distinctBy { it.id }.let { ws ->
            if (ws.size == 1) PrimitiveAttribution.Matched(ws.single())
            else PrimitiveAttribution.Failed("geometry_conflict", ws.map { it.id }, ws.map { it.id })
        }
        checks += "visible_lines" to lineAttr
    }
    if (checks.isEmpty()) {
        if (geometry.insertionMarker?.visibility == "invisible") return reject("marker_invisible")
        val pt = geometry.matrixOrigin
        if (geometry.matrixIsIdentity || (pt.x == 0f && pt.y == 0f)) return reject("no_verified_geometry")
        checks += "matrix_origin" to attributePrimitive(
            inside = { w -> pt.x >= w.bounds.left && pt.x < w.bounds.right && pt.y >= w.bounds.top && pt.y < w.bounds.bottom },
            overlaps = { w -> pt.x >= w.bounds.left && pt.x <= w.bounds.right && pt.y >= w.bounds.top && pt.y <= w.bounds.bottom },
        )
    }

    val failures = checks.mapNotNull { it.second as? PrimitiveAttribution.Failed }
    if (failures.isNotEmpty()) {
        val p = failures.firstOrNull { it.reason == "ambiguous_window_overlap" }
            ?: failures.firstOrNull { it.reason == "geometry_conflict" } ?: failures.first()
        return reject(p.reason, p.containingIds, p.overlappingIds)
    }
    val winners = checks.map { (it.second as PrimitiveAttribution.Matched).window }.distinctBy { it.id }
    if (winners.size != 1) return reject("geometry_conflict", winners.map { it.id }, winners.map { it.id })

    val winner = winners.single()
    val paneMap = assignWindowPanes(samePkg.toAppWindowSlices())
    return WindowAttributionOutcome.Attributed(
        winner.id, paneMap[winner.id] ?: "full", winner.bounds, checks.joinToString("+") { it.first }, samePkgCount, totalCount,
    )
}

internal interface CursorAnchorRequest {
    fun await(timeoutMs: Long): CursorAnchorProbeResult
    fun cancel()
}

internal interface CursorAnchorEnvironment {
    val sdkInt: Int
    fun session(): ImeSessionIdentity?
    fun editorContract(): ImeEditorContract?
    fun foregroundPackage(): String
    fun ensurePackageAllowed(pkg: String)
    fun checkNotMainThread()
    fun isGatewayImeSelected(): Boolean
    fun visibleAppWindows(): List<VisibleAppWindow>
    fun requestCursorAnchor(session: ImeSessionIdentity, preferLegacyOnly: Boolean = false): CursorAnchorRequest
    fun isFocusedNodeSensitive(): Boolean = false
}

internal data class CursorAnchorFocus(val sessionId: String, val windowId: Int, val pane: String, val editorBounds: Rect)
internal data class CursorAnchorFocusBounds(val sessionId: String, val windowId: Int, val pane: String, val editorBounds: IntRect)

private fun List<VisibleAppWindow>.toAppWindowSlices(): List<AppWindowSlice> =
    map { AppWindowSlice(it.id, it.packageName, it.bounds.left, it.bounds.top, it.bounds.right, it.bounds.bottom) }

private fun normalizeWindows(windows: List<VisibleAppWindow>): List<VisibleAppWindow> =
    windows.filter { !it.bounds.isEmpty }.sortedBy { it.id }

private fun FloatRect.toJson(): JSONObject =
    JSONObject().put("left", left.toDouble()).put("top", top.toDouble()).put("right", right.toDouble()).put("bottom", bottom.toDouble())

private fun ScreenInsertionMarker.toJson(): JSONObject = JSONObject()
    .put("top_x", top.x.toDouble()).put("top_y", top.y.toDouble())
    .put("baseline_x", baseline?.x?.toDouble() ?: JSONObject.NULL)
    .put("baseline_y", baseline?.y?.toDouble() ?: JSONObject.NULL)
    .put("bottom_x", bottom.x.toDouble()).put("bottom_y", bottom.y.toDouble())
    .put("flags", flags).put("visibility", visibility)

private fun buildContractDiag(contract: ImeEditorContract?): JSONObject = JSONObject()
    .put("contract_present", contract != null)
    .put("input_type_is_null", contract?.let { it.inputType == InputType.TYPE_NULL } ?: JSONObject.NULL)
    .put("input_type", contract?.inputType ?: JSONObject.NULL)
    .put("ime_options", contract?.imeOptions ?: JSONObject.NULL)

private sealed interface FetchOutcome {
    data class Ok(val probe: CursorAnchorProbeResult, val windowsAfter: List<VisibleAppWindow>) : FetchOutcome
    data class Stop(val reason: String) : FetchOutcome
}

/** 共用 2参过滤优先 + 1参有界兜底 + 前后会话/契约/敏感/窗口稳定性校验。 */
private fun fetchCursorAnchorWithFallback(
    env: CursorAnchorEnvironment,
    session: ImeSessionIdentity,
    pkg: String,
    contractBefore: ImeEditorContract,
    windowsBefore: List<VisibleAppWindow>,
    timeoutMs: Long,
    shouldFallback: (CursorAnchorProbeResult.Received) -> Boolean,
    wrapFallback: (CursorAnchorProbeResult.Received) -> CursorAnchorProbeResult.Received?,
): FetchOutcome {
    fun exec(preferLegacyOnly: Boolean): CursorAnchorProbeResult {
        val req = env.requestCursorAnchor(session, preferLegacyOnly)
        return try {
            req.await(timeoutMs)
        } catch (e: TimeoutException) {
            req.cancel(); throw e
        } catch (e: InterruptedException) {
            req.cancel(); Thread.currentThread().interrupt(); throw e
        }
    }

    var probe = try {
        exec(false)
    } catch (_: TimeoutException) {
        return FetchOutcome.Stop("timeout")
    } catch (_: InterruptedException) {
        return FetchOutcome.Stop("interrupted")
    }

    if (probe is CursorAnchorProbeResult.Received &&
        probe.requestMode == CursorUpdateRequestMode.FILTERED_2ARG &&
        shouldFallback(probe)
    ) {
        val mid = env.editorContract()
        if (mid != null && isPasswordInputType(mid.inputType)) return FetchOutcome.Stop("sensitive_field")
        if (env.isFocusedNodeSensitive()) return FetchOutcome.Stop("sensitive_field")
        if (env.session() == session && env.foregroundPackage() == pkg && env.isGatewayImeSelected() && mid == contractBefore) {
            val fb = try {
                exec(true)
            } catch (_: TimeoutException) {
                null
            } catch (_: InterruptedException) {
                return FetchOutcome.Stop("interrupted")
            }
            if (fb is CursorAnchorProbeResult.Received) wrapFallback(fb)?.let { probe = it }
        }
    }

    val contractAfter = env.editorContract()
    if (contractAfter != null && isPasswordInputType(contractAfter.inputType)) return FetchOutcome.Stop("sensitive_field")
    if (env.isFocusedNodeSensitive()) return FetchOutcome.Stop("sensitive_field")
    val windowsAfter = normalizeWindows(env.visibleAppWindows())
    if (env.session() != session || env.foregroundPackage() != pkg || !env.isGatewayImeSelected() ||
        contractAfter != contractBefore || windowsBefore != windowsAfter
    ) return FetchOutcome.Stop("context_changed")
    return FetchOutcome.Ok(probe, windowsAfter)
}

internal fun readCursorAnchor(service: GatewayA11yService, state: JSONObject): JSONObject =
    readCursorAnchor(AndroidCursorAnchorEnvironment(service), state)

internal fun readCursorAnchor(
    env: CursorAnchorEnvironment,
    state: JSONObject,
    timeoutMs: Long = 2_000L,
): JSONObject {
    fun unavailable(reason: String) = state.put("ime_cursor_anchor", JSONObject.NULL).put("ime_cursor_anchor_reason", reason)

    val session = env.session() ?: return unavailable("no_input_target")
    val pkg = env.foregroundPackage()
    if (pkg.isBlank() || !session.belongsTo(pkg)) return unavailable("no_input_target")
    env.ensurePackageAllowed(pkg)
    env.checkNotMainThread()

    return try {
        if (!env.isGatewayImeSelected()) return unavailable("no_input_target")
        val contractBefore = env.editorContract()
            ?: return unavailable("no_input_target").put("ime_editor_contract_diag", buildContractDiag(null))
        if (isPasswordInputType(contractBefore.inputType) || env.isFocusedNodeSensitive()) return unavailable("sensitive_field")
        if (contractBefore.inputType == InputType.TYPE_NULL) {
            return unavailable("input_type_null").put("ime_editor_contract_diag", buildContractDiag(contractBefore))
        }
        val windowsBefore = normalizeWindows(env.visibleAppWindows())
        val fetched = fetchCursorAnchorWithFallback(
            env, session, pkg, contractBefore, windowsBefore, timeoutMs,
            shouldFallback = { it.geometry == null || (!it.geometry.hasPrimaryGeometry && it.geometry.matrixIsIdentity) },
            wrapFallback = { fb ->
                fb.geometry?.let { g ->
                    fb.copy(
                        geometry = g.copy(requestMode = CursorUpdateRequestMode.LEGACY_1ARG_AFTER_EMPTY_FILTERED),
                        requestMode = CursorUpdateRequestMode.LEGACY_1ARG_AFTER_EMPTY_FILTERED,
                    )
                }
            },
        )
        val ok = when (fetched) {
            is FetchOutcome.Stop -> return unavailable(fetched.reason).apply {
                if (fetched.reason == "timeout") put("ime_editor_contract_diag", buildContractDiag(contractBefore))
            }
            is FetchOutcome.Ok -> fetched
        }
        val contractDiag = buildContractDiag(contractBefore)
        when (val outcome = ok.probe) {
            is CursorAnchorProbeResult.Rejected -> {
                if (outcome == CursorAnchorProbeResult.Rejected.SENSITIVE_FIELD) return unavailable("sensitive_field")
                unavailable(outcome.name.lowercase()).put("ime_editor_contract_diag", contractDiag)
            }
            is CursorAnchorProbeResult.Declined ->
                unavailable("request_declined").put("ime_editor_contract_diag", contractDiag)
            is CursorAnchorProbeResult.Received -> {
                val g = outcome.geometry ?: return unavailable("no_verified_geometry").put("ime_editor_contract_diag", contractDiag)
                when (val attr = attributeCursorAnchorToDisjointWindow(g, pkg, ok.windowsAfter)) {
                    is WindowAttributionOutcome.Rejected ->
                        unavailable(attr.reason).put("ime_editor_contract_diag", contractDiag)
                    is WindowAttributionOutcome.Attributed -> {
                        val lines = JSONArray().apply { g.visibleLineBounds.forEach { put(it.toJson()) } }
                        val anchor = JSONObject()
                            .put("request_mode", g.requestMode.wireName)
                            .put("matrix_origin", JSONObject().put("x", g.matrixOrigin.x.toDouble()).put("y", g.matrixOrigin.y.toDouble()))
                            .put("matrix_is_identity", g.matrixIsIdentity)
                            .put("editor_bounds", g.editorBounds?.toJson() ?: JSONObject.NULL)
                            .put("insertion_marker", g.insertionMarker?.toJson() ?: JSONObject.NULL)
                            .put("visible_line_bounds_count", g.visibleLineTotalCount)
                            .put("visible_line_bounds", lines)
                            .put("window_id", attr.windowId)
                            .put("pane", attr.pane)
                            .put("window_bounds", JSONArray(listOf(attr.windowBounds.left, attr.windowBounds.top, attr.windowBounds.right, attr.windowBounds.bottom)))
                            .put("session_id", session.id)
                            .put("session_generation", session.generation)
                            .put("geometry_source", attr.geometrySource)
                            .put("same_package_window_count", attr.samePackageWindowCount)
                            .put("total_app_window_count", attr.totalAppWindowCount)
                        state.put("ime_cursor_anchor", anchor).put("ime_editor_contract_diag", contractDiag)
                    }
                }
            }
        }
    } catch (_: SecurityException) {
        unavailable("access_denied")
    } catch (_: ExecutionException) {
        unavailable("request_failed")
    }
}

/** 生产侧 IME_CURSOR_ANCHOR 实时归属入口（零缓存、仅 SAME_APP_MULTI、严格互不重叠）。 */
internal fun resolveCursorAnchorFocus(service: GatewayA11yService, timeoutMs: Long = 600L): CursorAnchorFocus? =
    resolveCursorAnchorFocusBounds(AndroidCursorAnchorEnvironment(service), timeoutMs)?.let { r ->
        CursorAnchorFocus(r.sessionId, r.windowId, r.pane, Rect(r.editorBounds.left, r.editorBounds.top, r.editorBounds.right, r.editorBounds.bottom))
    }

internal fun resolveCursorAnchorFocusBounds(env: CursorAnchorEnvironment, timeoutMs: Long = 600L): CursorAnchorFocusBounds? {
    if (timeoutMs <= 0L || runCatching { env.checkNotMainThread() }.isFailure) return null
    val session = env.session()?.takeIf { FocusIdentity.isImeSessionId(it.id) } ?: return null
    val pkg = env.foregroundPackage()
    if (pkg.isBlank() || !session.belongsTo(pkg) || runCatching { env.ensurePackageAllowed(pkg) }.isFailure) return null
    return try {
        if (!env.isGatewayImeSelected()) return null
        val contractBefore = env.editorContract() ?: return null
        if (contractBefore.inputType == InputType.TYPE_NULL || isPasswordInputType(contractBefore.inputType) || env.isFocusedNodeSensitive()) return null
        val windowsBefore = normalizeWindows(env.visibleAppWindows())
        if (classifyWindowTopology(windowsBefore.toAppWindowSlices()) != WindowTopology.SAME_APP_MULTI) return null

        val ok = fetchCursorAnchorWithFallback(
            env, session, pkg, contractBefore, windowsBefore, timeoutMs,
            shouldFallback = { it.geometry?.editorBounds == null },
            wrapFallback = { fb -> fb.takeIf { it.geometry?.editorBounds != null } },
        ) as? FetchOutcome.Ok ?: return null
        if (classifyWindowTopology(ok.windowsAfter.toAppWindowSlices()) != WindowTopology.SAME_APP_MULTI) return null

        val g = (ok.probe as? CursorAnchorProbeResult.Received)?.geometry ?: return null
        val eb = g.editorBounds ?: return null
        if (!eb.left.isFinite() || !eb.top.isFinite() || !eb.right.isFinite() || !eb.bottom.isFinite()) return null
        val rounded = IntRect(Math.round(eb.left), Math.round(eb.top), Math.round(eb.right), Math.round(eb.bottom))
        if (rounded.isEmpty) return null

        val attr = attributeCursorAnchorToDisjointWindow(g, pkg, ok.windowsAfter) as? WindowAttributionOutcome.Attributed ?: return null
        if (attr.pane.isBlank() || attr.pane == "full" || !attr.windowBounds.containsRect(rounded)) return null
        val overlapsOther = ok.windowsAfter.any { w ->
            w.id != attr.windowId && rounded.left < w.bounds.right && w.bounds.left < rounded.right &&
                rounded.top < w.bounds.bottom && w.bounds.top < rounded.bottom
        }
        if (overlapsOther) return null
        CursorAnchorFocusBounds(session.id, attr.windowId, attr.pane, rounded)
    } catch (_: SecurityException) { null } catch (_: ExecutionException) { null } catch (_: IllegalStateException) { null }
}

private class AndroidCursorAnchorEnvironment(private val service: GatewayA11yService) : CursorAnchorEnvironment {
    private val gatewayIme by lazy(LazyThreadSafetyMode.NONE) { ComponentName(service, GatewayIme::class.java) }
    override val sdkInt: Int get() = Build.VERSION.SDK_INT
    override fun session(): ImeSessionIdentity? = ImeBridge.session()
    override fun editorContract(): ImeEditorContract? = ImeBridge.editorContract
    override fun foregroundPackage(): String = service.foregroundPackage()
    override fun ensurePackageAllowed(pkg: String) = ensureTargetPackageAllowed(pkg, Gateway.skills::isBlockedApp)
    override fun checkNotMainThread() = check(Looper.myLooper() != Looper.getMainLooper())
    override fun isGatewayImeSelected(): Boolean =
        Settings.Secure.getString(service.contentResolver, Settings.Secure.DEFAULT_INPUT_METHOD)
            ?.let(ComponentName::unflattenFromString) == gatewayIme

    override fun visibleAppWindows(): List<VisibleAppWindow> = service.windows.mapNotNull { w ->
        if (w.type != AccessibilityWindowInfo.TYPE_APPLICATION) return@mapNotNull null
        val b = Rect().also(w::getBoundsInScreen).let { IntRect(it.left, it.top, it.right, it.bottom) }
        if (b.isEmpty) return@mapNotNull null
        VisibleAppWindow(w.id, runCatching { w.root?.packageName?.toString() }.getOrNull(), w.isActive, w.isFocused, b)
    }

    override fun requestCursorAnchor(session: ImeSessionIdentity, preferLegacyOnly: Boolean): CursorAnchorRequest {
        val raw = ImeBridge.requestCursorAnchor(session, service.mainExecutor, Build.VERSION.SDK_INT, preferLegacyOnly)
        return object : CursorAnchorRequest {
            override fun await(timeoutMs: Long): CursorAnchorProbeResult = raw.get(timeoutMs, TimeUnit.MILLISECONDS)
            override fun cancel() { raw.cancel(false) }
        }
    }

    override fun isFocusedNodeSensitive(): Boolean {
        val node = try { service.focusedEditable() } catch (_: SecurityException) { return true } ?: return false
        val sensitiveBefore = node.isPassword || (Build.VERSION.SDK_INT >= 34 && node.isAccessibilityDataSensitive)
        if (sensitiveBefore) return true
        return try {
            node.refresh() && (node.isPassword || (Build.VERSION.SDK_INT >= 34 && node.isAccessibilityDataSensitive))
        } catch (_: SecurityException) { true }
    }
}
