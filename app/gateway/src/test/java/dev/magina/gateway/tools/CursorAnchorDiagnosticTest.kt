package dev.magina.gateway.tools

import android.text.InputType
import dev.magina.gateway.a11y.IntRect
import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.ime.AffineMatrix2D
import dev.magina.gateway.ime.CursorAnchorProbeResult
import dev.magina.gateway.ime.CursorUpdateRequestMode
import dev.magina.gateway.ime.FloatRect
import dev.magina.gateway.ime.ImeEditorContract
import dev.magina.gateway.ime.ImeSessionIdentity
import dev.magina.gateway.ime.RawCursorAnchorData
import dev.magina.gateway.ime.ScreenCursorAnchorGeometry
import dev.magina.gateway.ime.ScreenInsertionMarker
import dev.magina.gateway.ime.transformCursorAnchor
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.TimeoutException

class CursorAnchorDiagnosticTest {
    private val pkg = "com.tencent.mm"
    private val fieldId = 0x7f090042
    private val pa2553Left = VisibleAppWindow(10, pkg, false, false, IntRect(0, 0, 985, 1968))
    private val pa2553Right = VisibleAppWindow(20, pkg, true, true, IntRect(989, 0, 2800, 1968))
    private val pa2553Windows = listOf(pa2553Left, pa2553Right)

    private fun geom(
        dx: Float, dy: Float,
        localBounds: FloatRect? = FloatRect(0f, 0f, 1200f, 120f),
        markerX: Float = 24f,
        markerFlags: Int = ScreenInsertionMarker.FLAG_HAS_VISIBLE_REGION,
        localLines: List<FloatRect> = emptyList(),
        mode: CursorUpdateRequestMode = CursorUpdateRequestMode.FILTERED_2ARG,
    ): ScreenCursorAnchorGeometry = requireNotNull(
        transformCursorAnchor(
            RawCursorAnchorData(
                AffineMatrix2D.translation(dx, dy).values, localBounds,
                markerX, 16f, 60f, 76f, markerFlags, localLines,
            ),
            fieldId = fieldId, requestMode = mode,
        ),
    )

    private class FakeEnv(
        override var sdkInt: Int = 35,
        var session: ImeSessionIdentity? = ImeSessionIdentity("ime|0123456789abcdef01234567", "com.tencent.mm", true, 7L),
        var contract: ImeEditorContract? = ImeEditorContract(
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE, 0x04, 0, null, 0x7f090042, true, false, true,
        ),
        var foregroundPackage: String = "com.tencent.mm",
        var gatewayImeSelected: Boolean = true,
        var windows: List<VisibleAppWindow> = emptyList(),
        var onRequest: (FakeEnv, Boolean) -> CursorAnchorProbeResult = { _, _ -> CursorAnchorProbeResult.Declined(false, false) },
        var throwTimeout: Boolean = false,
        var onMainThread: Boolean = false,
        var packageBlocked: Boolean = false,
        var focusedNodeSensitive: Boolean = false,
    ) : CursorAnchorEnvironment {
        var requestCalls = 0
        var cancelCalls = 0
        val legacyFlags = mutableListOf<Boolean>()
        override fun session() = session
        override fun editorContract() = contract
        override fun foregroundPackage() = foregroundPackage
        override fun ensurePackageAllowed(pkg: String) { if (packageBlocked) throw GatewayError(ErrorCode.E_BLOCKED, "blocked: $pkg") }
        override fun checkNotMainThread() { if (onMainThread) throw IllegalStateException("main thread") }
        override fun isGatewayImeSelected() = gatewayImeSelected
        override fun visibleAppWindows() = windows
        override fun isFocusedNodeSensitive() = focusedNodeSensitive
        override fun requestCursorAnchor(session: ImeSessionIdentity, preferLegacyOnly: Boolean): CursorAnchorRequest {
            requestCalls++; legacyFlags += preferLegacyOnly
            return object : CursorAnchorRequest {
                override fun await(timeoutMs: Long) = if (throwTimeout) throw TimeoutException("timeout") else onRequest(this@FakeEnv, preferLegacyOnly)
                override fun cancel() { cancelCalls++ }
            }
        }
    }

    @Test
    fun `disjoint PA2553 left and right panes attribute accurately and support 1-arg fallback`() {
        val rightGeom = geom(1040f, 1780f, FloatRect(0f, 0f, 1500f, 120f), localLines = listOf(FloatRect(12f, 16f, 600f, 76f)))
        val rightEnv = FakeEnv(windows = pa2553Windows, onRequest = { _, _ ->
            CursorAnchorProbeResult.Received(rightGeom, CursorUpdateRequestMode.FILTERED_2ARG, true, null)
        })
        val rightReply = readCursorAnchor(rightEnv, JSONObject())
        assertFalse(rightReply.has("ime_cursor_anchor_reason"))
        assertEquals(1, rightEnv.requestCalls)
        val anchor = rightReply.getJSONObject("ime_cursor_anchor")
        assertEquals(20, anchor.getInt("window_id"))
        assertEquals("right", anchor.getString("pane"))
        assertEquals("editor_bounds+insertion_marker+visible_lines", anchor.getString("geometry_source"))
        assertEquals("filtered_2arg", anchor.getString("request_mode"))
        assertEquals(7L, anchor.getLong("session_generation"))
        assertEquals(2, anchor.getInt("same_package_window_count"))
        val eb = anchor.getJSONObject("editor_bounds")
        assertEquals(listOf(1040.0, 1780.0, 2540.0, 1900.0), listOf(eb.getDouble("left"), eb.getDouble("top"), eb.getDouble("right"), eb.getDouble("bottom")))

        val leftGeom = geom(60f, 160f, FloatRect(0f, 0f, 800f, 100f))
        val leftReply = readCursorAnchor(FakeEnv(windows = pa2553Windows, onRequest = { _, _ ->
            CursorAnchorProbeResult.Received(leftGeom, CursorUpdateRequestMode.FILTERED_2ARG, true, null)
        }), JSONObject())
        assertEquals(10, leftReply.getJSONObject("ime_cursor_anchor").getInt("window_id"))
        assertEquals("left", leftReply.getJSONObject("ime_cursor_anchor").getString("pane"))

        val emptyFiltered = requireNotNull(transformCursorAnchor(RawCursorAnchorData(AffineMatrix2D.identity().values), fieldId, CursorUpdateRequestMode.FILTERED_2ARG))
        val legacyMarker = geom(1040f, 1780f, localBounds = null, mode = CursorUpdateRequestMode.LEGACY_1ARG)
        val fbEnv = FakeEnv(windows = pa2553Windows, onRequest = { _, legacy ->
            if (!legacy) CursorAnchorProbeResult.Received(emptyFiltered, CursorUpdateRequestMode.FILTERED_2ARG, true, null)
            else CursorAnchorProbeResult.Received(legacyMarker, CursorUpdateRequestMode.LEGACY_1ARG, null, true)
        })
        val fbAnchor = readCursorAnchor(fbEnv, JSONObject()).getJSONObject("ime_cursor_anchor")
        assertEquals(listOf(false, true), fbEnv.legacyFlags)
        assertEquals(20, fbAnchor.getInt("window_id"))
        assertEquals("right", fbAnchor.getString("pane"))
        assertEquals("insertion_marker", fbAnchor.getString("geometry_source"))
        assertEquals("legacy_1arg_after_empty_filtered", fbAnchor.getString("request_mode"))
        assertTrue(fbAnchor.isNull("editor_bounds"))
    }

    @Test
    fun `overlapping, cross-app, seam, identity, conflict, invisible, drift, TYPE_NULL and sensitive fail closed`() {
        val overlapWins = listOf(
            VisibleAppWindow(10, pkg, false, false, IntRect(0, 0, 1400, 1000)),
            VisibleAppWindow(20, pkg, true, true, IntRect(400, 100, 1800, 1000)),
        )
        val overlapReply = readCursorAnchor(FakeEnv(windows = overlapWins, onRequest = { _, _ ->
            CursorAnchorProbeResult.Received(geom(500f, 600f, FloatRect(0f, 0f, 600f, 100f)), CursorUpdateRequestMode.FILTERED_2ARG, true, null)
        }), JSONObject())
        assertTrue(overlapReply.isNull("ime_cursor_anchor"))
        assertEquals("ambiguous_window_overlap", overlapReply.getString("ime_cursor_anchor_reason"))

        fun assertRejected(reason: String, g: ScreenCursorAnchorGeometry, wins: List<VisibleAppWindow> = pa2553Windows) {
            val out = attributeCursorAnchorToDisjointWindow(g, pkg, wins)
            assertTrue("expected $reason, got $out", out is WindowAttributionOutcome.Rejected && out.reason == reason)
        }
        assertRejected("ambiguous_window_overlap", geom(200f, 600f, FloatRect(0f, 0f, 500f, 100f)), overlapWins)

        val rightEditor = geom(1040f, 1780f, FloatRect(0f, 0f, 1000f, 120f))
        listOf(
            VisibleAppWindow(99, "com.other.floating", false, false, IntRect(1200, 1700, 1600, 1950)),
            VisibleAppWindow(100, "com.android.launcher", false, false, IntRect(0, 0, 200, 200)),
            VisibleAppWindow(101, null, false, false, IntRect(0, 0, 200, 200)),
        ).forEach { assertRejected("cross_app_or_unknown_window", rightEditor, pa2553Windows + it) }

        val touching = listOf(
            VisibleAppWindow(10, pkg, false, false, IntRect(0, 0, 985, 1968)),
            VisibleAppWindow(20, pkg, true, true, IntRect(985, 0, 2800, 1968)),
        )
        val fullRight = attributeCursorAnchorToDisjointWindow(geom(985f, 1780f, FloatRect(0f, 0f, 1815f, 120f), markerX = 20f), pkg, touching)
        assertTrue(fullRight is WindowAttributionOutcome.Attributed && fullRight.windowId == 20)
        assertRejected("ambiguous_window_overlap", geom(985f, 1780f, localBounds = null, markerX = 0f), touching)

        val bareIdentity = requireNotNull(transformCursorAnchor(RawCursorAnchorData(AffineMatrix2D.identity().values), fieldId, CursorUpdateRequestMode.LEGACY_1ARG))
        assertRejected("no_verified_geometry", bareIdentity)
        assertRejected("geometry_conflict", geom(1040f, 1780f, FloatRect(0f, 0f, 1000f, 120f), markerX = -500f))
        assertRejected("marker_invisible", geom(1040f, 1780f, localBounds = null, markerFlags = ScreenInsertionMarker.FLAG_HAS_INVISIBLE_REGION))

        val rightGeom = geom(1040f, 1780f)
        val staleReply = readCursorAnchor(FakeEnv(windows = pa2553Windows, onRequest = { e, _ ->
            e.session = e.session!!.copy(generation = e.session!!.generation + 1)
            CursorAnchorProbeResult.Received(rightGeom, CursorUpdateRequestMode.FILTERED_2ARG, true, null)
        }), JSONObject())
        assertEquals("context_changed", staleReply.getString("ime_cursor_anchor_reason"))

        val driftReply = readCursorAnchor(FakeEnv(windows = pa2553Windows, onRequest = { e, _ ->
            e.windows = listOf(pa2553Left, pa2553Right.copy(bounds = IntRect(990, 0, 2800, 1968)))
            CursorAnchorProbeResult.Received(rightGeom, CursorUpdateRequestMode.FILTERED_2ARG, true, null)
        }), JSONObject())
        assertEquals("context_changed", driftReply.getString("ime_cursor_anchor_reason"))

        val nullEnv = FakeEnv(windows = pa2553Windows, contract = ImeEditorContract(InputType.TYPE_NULL, 0, 0, null, 0))
        val nullReply = readCursorAnchor(nullEnv, JSONObject())
        assertEquals("input_type_null", nullReply.getString("ime_cursor_anchor_reason"))
        assertEquals(0, nullEnv.requestCalls)
        assertTrue(nullReply.getJSONObject("ime_editor_contract_diag").getBoolean("input_type_is_null"))

        val pwdEnv = FakeEnv(windows = pa2553Windows, contract = ImeEditorContract(InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD, 0, 0, null, fieldId))
        val pwdReply = readCursorAnchor(pwdEnv, JSONObject())
        assertEquals("sensitive_field", pwdReply.getString("ime_cursor_anchor_reason"))
        assertEquals(0, pwdEnv.requestCalls)
        assertFalse(pwdReply.has("ime_editor_contract_diag"))

        val sensAfter = FakeEnv(windows = pa2553Windows, onRequest = { e, _ ->
            e.focusedNodeSensitive = true
            CursorAnchorProbeResult.Received(rightGeom, CursorUpdateRequestMode.FILTERED_2ARG, true, null)
        })
        val sensReply = readCursorAnchor(sensAfter, JSONObject())
        assertEquals("sensitive_field", sensReply.getString("ime_cursor_anchor_reason"))
        assertFalse(sensReply.has("ime_editor_contract_diag"))
    }

    @Test
    fun `resolveCursorAnchorFocusBounds resolves panes, supports legacy fallback, never caches, and fails closed`() {
        val liveWins = listOf(
            VisibleAppWindow(10, pkg, false, false, IntRect(0, 0, 923, 1968)),
            VisibleAppWindow(20, pkg, true, true, IntRect(927, 0, 2800, 1968)),
        )
        var height = 112f
        val env = FakeEnv(windows = liveWins, onRequest = { _, _ ->
            CursorAnchorProbeResult.Received(geom(1048f, 1834f, FloatRect(0f, 0f, 1530f, height)), CursorUpdateRequestMode.FILTERED_2ARG, true, null)
        })
        val first = requireNotNull(resolveCursorAnchorFocusBounds(env))
        assertEquals(CursorAnchorFocusBounds("ime|0123456789abcdef01234567", 20, "right", IntRect(1048, 1834, 2578, 1946)), first)
        height = 124f
        val second = requireNotNull(resolveCursorAnchorFocusBounds(env))
        assertEquals(2, env.requestCalls)
        assertEquals(IntRect(1048, 1834, 2578, 1958), second.editorBounds)

        val leftRes = resolveCursorAnchorFocusBounds(FakeEnv(windows = liveWins, onRequest = { _, _ ->
            CursorAnchorProbeResult.Received(geom(40f, 1800f, FloatRect(0f, 0f, 800f, 100f)), CursorUpdateRequestMode.FILTERED_2ARG, true, null)
        }))
        assertEquals(CursorAnchorFocusBounds("ime|0123456789abcdef01234567", 10, "left", IntRect(40, 1800, 840, 1900)), leftRes)

        val fbEnv = FakeEnv(windows = liveWins, onRequest = { _, legacy ->
            val g = if (!legacy) geom(1048f, 1834f, localBounds = null) else geom(1048f, 1834f, FloatRect(0f, 0f, 1530f, 112f))
            CursorAnchorProbeResult.Received(g, if (legacy) CursorUpdateRequestMode.LEGACY_1ARG else CursorUpdateRequestMode.FILTERED_2ARG, true, if (legacy) true else null)
        })
        assertNotNull(resolveCursorAnchorFocusBounds(fbEnv))
        assertEquals(listOf(false, true), fbEnv.legacyFlags)

        val okGeom = geom(1048f, 1834f, FloatRect(0f, 0f, 1500f, 100f))
        val okReply: (FakeEnv, Boolean) -> CursorAnchorProbeResult = { _, _ ->
            CursorAnchorProbeResult.Received(okGeom, CursorUpdateRequestMode.FILTERED_2ARG, true, null)
        }
        // 零 IPC 提前拦截用例：单窗、跨包、主线程、受阻包、TYPE_NULL、密码、前置敏感节点
        listOf(
            FakeEnv(windows = listOf(pa2553Right), onRequest = okReply),
            FakeEnv(windows = listOf(pa2553Right, VisibleAppWindow(99, "com.other.app", false, false, IntRect(0, 0, 900, 1968))), onRequest = okReply),
            FakeEnv(windows = pa2553Windows, onMainThread = true, onRequest = okReply),
            FakeEnv(windows = pa2553Windows, packageBlocked = true, onRequest = okReply),
            FakeEnv(windows = pa2553Windows, contract = ImeEditorContract(InputType.TYPE_NULL, 0, 0, null, 0), onRequest = okReply),
            FakeEnv(windows = pa2553Windows, contract = ImeEditorContract(InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD, 0, 0, null, fieldId), onRequest = okReply),
            FakeEnv(windows = pa2553Windows, focusedNodeSensitive = true, onRequest = okReply),
        ).forEach { e ->
            assertNull(resolveCursorAnchorFocusBounds(e))
            assertEquals(0, e.requestCalls)
        }

        // 回调期变敏感、重叠双窗、仅 marker 无 editorBounds、会话/窗口漂移、超时取消
        listOf(
            FakeEnv(windows = pa2553Windows, onRequest = { e, _ -> e.focusedNodeSensitive = true; okReply(e, false) }),
            FakeEnv(windows = listOf(VisibleAppWindow(10, pkg, false, false, IntRect(0, 0, 1800, 1968)), VisibleAppWindow(20, pkg, true, true, IntRect(800, 0, 2800, 1968))), onRequest = okReply),
            FakeEnv(windows = pa2553Windows, onRequest = { _, legacy -> CursorAnchorProbeResult.Received(geom(1048f, 1834f, localBounds = null), if (legacy) CursorUpdateRequestMode.LEGACY_1ARG else CursorUpdateRequestMode.FILTERED_2ARG, true, if (legacy) true else null) }),
            FakeEnv(windows = pa2553Windows, onRequest = { e, _ -> e.session = e.session!!.copy(generation = e.session!!.generation + 1); okReply(e, false) }),
            FakeEnv(windows = pa2553Windows, onRequest = { e, _ -> e.windows = listOf(pa2553Left, pa2553Right.copy(bounds = IntRect(990, 0, 2800, 1968))); okReply(e, false) }),
        ).forEach { assertNull(resolveCursorAnchorFocusBounds(it)) }

        val timeoutEnv = FakeEnv(windows = pa2553Windows, throwTimeout = true)
        assertNull(resolveCursorAnchorFocusBounds(timeoutEnv))
        assertEquals(1, timeoutEnv.cancelCalls)
    }
}
