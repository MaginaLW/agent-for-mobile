package dev.magina.gateway.ime

import android.annotation.SuppressLint
import android.graphics.Matrix
import android.graphics.PointF
import android.graphics.RectF
import android.inputmethodservice.InputMethodService
import android.os.Build
import android.os.SystemClock
import android.text.InputType
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.inputmethod.CursorAnchorInfo
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.ExtractedTextRequest
import android.view.inputmethod.InputConnection
import androidx.annotation.RequiresApi
import java.security.MessageDigest
import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executor
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs

internal data class FloatPoint(val x: Float, val y: Float) {
    val isFinite: Boolean get() = x.isFinite() && y.isFinite()
}

internal data class FloatRect(val left: Float, val top: Float, val right: Float, val bottom: Float) {
    val isFinite: Boolean get() = left.isFinite() && top.isFinite() && right.isFinite() && bottom.isFinite()
    val isFiniteAndNonEmpty: Boolean get() = isFinite && left < right && top < bottom
}

/** 与 Android SkMatrix (3x3 行主序) 对齐的纯 Kotlin 仿射矩阵。 */
internal class AffineMatrix2D(values: FloatArray) {
    val values: FloatArray = values.copyOf()
    init { require(this.values.size == 9) { "Matrix must have 9 elements" } }

    val isFinite: Boolean get() = values.all(Float::isFinite)
    val isAffine: Boolean get() = isFinite && values[6] == 0f && values[7] == 0f && values[8] == 1f
    val determinant: Double get() = values[0].toDouble() * values[4].toDouble() - values[1].toDouble() * values[3].toDouble()
    val isInvertible: Boolean get() = isAffine && determinant.isFinite() && abs(determinant) > 1e-9
    val isIdentity: Boolean get() = values[0] == 1f && values[1] == 0f && values[2] == 0f &&
        values[3] == 0f && values[4] == 1f && values[5] == 0f && values[6] == 0f && values[7] == 0f && values[8] == 1f

    fun mapPoint(x: Float, y: Float): FloatPoint? {
        if (!isAffine || !x.isFinite() || !y.isFinite()) return null
        return FloatPoint(values[0] * x + values[1] * y + values[2], values[3] * x + values[4] * y + values[5]).takeIf { it.isFinite }
    }

    fun mapRect(rect: FloatRect): FloatRect? {
        if (!isAffine || !rect.isFiniteAndNonEmpty) return null
        val pts = listOf(
            mapPoint(rect.left, rect.top), mapPoint(rect.right, rect.top),
            mapPoint(rect.left, rect.bottom), mapPoint(rect.right, rect.bottom),
        ).map { it ?: return null }
        return FloatRect(pts.minOf { it.x }, pts.minOf { it.y }, pts.maxOf { it.x }, pts.maxOf { it.y }).takeIf { it.isFiniteAndNonEmpty }
    }

    fun origin(): FloatPoint? = mapPoint(0f, 0f)

    companion object {
        fun translation(dx: Float, dy: Float) = AffineMatrix2D(floatArrayOf(1f, 0f, dx, 0f, 1f, dy, 0f, 0f, 1f))
        fun scaleAndTranslate(sx: Float, sy: Float, dx: Float, dy: Float) = AffineMatrix2D(floatArrayOf(sx, 0f, dx, 0f, sy, dy, 0f, 0f, 1f))
        fun identity() = translation(0f, 0f)
    }
}

internal enum class CursorUpdateRequestMode(val wireName: String) {
    FILTERED_2ARG("filtered_2arg"),
    LEGACY_1ARG("legacy_1arg"),
    LEGACY_1ARG_AFTER_EMPTY_FILTERED("legacy_1arg_after_empty_filtered"),
}

internal data class RawCursorAnchorData(
    val matrixValues: FloatArray,
    val localEditorBounds: FloatRect? = null,
    val insertionMarkerHorizontal: Float = Float.NaN,
    val insertionMarkerTop: Float = Float.NaN,
    val insertionMarkerBaseline: Float = Float.NaN,
    val insertionMarkerBottom: Float = Float.NaN,
    val insertionMarkerFlags: Int = 0,
    val localVisibleLineBounds: List<FloatRect> = emptyList(),
    val hasMatrix: Boolean = true,
)

internal data class ScreenInsertionMarker(val top: FloatPoint, val baseline: FloatPoint?, val bottom: FloatPoint, val flags: Int) {
    val hasVisibleRegion: Boolean get() = (flags and FLAG_HAS_VISIBLE_REGION) != 0
    val hasInvisibleRegion: Boolean get() = (flags and FLAG_HAS_INVISIBLE_REGION) != 0
    val isRtl: Boolean get() = (flags and FLAG_IS_RTL) != 0
    val visibility: String get() = when {
        hasVisibleRegion && hasInvisibleRegion -> "partially_visible"
        hasVisibleRegion -> "visible"
        hasInvisibleRegion -> "invisible"
        else -> "unspecified"
    }
    fun segmentBounds() = FloatRect(minOf(top.x, bottom.x), minOf(top.y, bottom.y), maxOf(top.x, bottom.x), maxOf(top.y, bottom.y))
    companion object {
        const val FLAG_HAS_VISIBLE_REGION = 1
        const val FLAG_HAS_INVISIBLE_REGION = 2
        const val FLAG_IS_RTL = 4
    }
}

internal data class ScreenCursorAnchorGeometry(
    val fieldId: Int,
    val requestMode: CursorUpdateRequestMode,
    val matrixOrigin: FloatPoint,
    val matrixIsIdentity: Boolean,
    val editorBounds: FloatRect?,
    val insertionMarker: ScreenInsertionMarker?,
    val visibleLineBounds: List<FloatRect>,
    val visibleLineTotalCount: Int,
) {
    val usableInsertionMarker: ScreenInsertionMarker? get() = insertionMarker?.takeIf { it.visibility != "invisible" }
    val hasPrimaryGeometry: Boolean get() = editorBounds != null || usableInsertionMarker != null || visibleLineBounds.isNotEmpty()
}

internal fun transformCursorAnchor(raw: RawCursorAnchorData, fieldId: Int, requestMode: CursorUpdateRequestMode): ScreenCursorAnchorGeometry? {
    if (!raw.hasMatrix || raw.matrixValues.size != 9) return null
    val matrix = AffineMatrix2D(raw.matrixValues)
    if (!matrix.isInvertible) return null
    val origin = matrix.origin() ?: return null
    val editorBounds = raw.localEditorBounds?.takeIf { it.isFiniteAndNonEmpty }?.let(matrix::mapRect)
    val marker = if (raw.insertionMarkerHorizontal.isFinite() && raw.insertionMarkerTop.isFinite() && raw.insertionMarkerBottom.isFinite()) {
        val topPt = matrix.mapPoint(raw.insertionMarkerHorizontal, raw.insertionMarkerTop)
        val bottomPt = matrix.mapPoint(raw.insertionMarkerHorizontal, raw.insertionMarkerBottom)
        val basePt = if (raw.insertionMarkerBaseline.isFinite()) matrix.mapPoint(raw.insertionMarkerHorizontal, raw.insertionMarkerBaseline) else null
        if (topPt != null && bottomPt != null) ScreenInsertionMarker(topPt, basePt, bottomPt, raw.insertionMarkerFlags) else null
    } else null
    val mapped = mutableListOf<FloatRect>()
    var validCount = 0
    for (line in raw.localVisibleLineBounds) {
        val screen = line.takeIf { it.isFiniteAndNonEmpty }?.let(matrix::mapRect) ?: continue
        validCount++
        if (mapped.size < 8) mapped += screen
    }
    return ScreenCursorAnchorGeometry(fieldId, requestMode, origin, matrix.isIdentity, editorBounds, marker, mapped, validCount)
}

internal fun extractRawCursorAnchor(info: CursorAnchorInfo): RawCursorAnchorData? {
    val values = FloatArray(9).also { (info.matrix ?: return null).getValues(it) }
    val localBounds = if (Build.VERSION.SDK_INT >= 33) info.editorBoundsInfo?.editorBounds?.let { FloatRect(it.left, it.top, it.right, it.bottom) } else null
    val localLines = if (Build.VERSION.SDK_INT >= 34) info.visibleLineBounds.mapNotNull { it?.let { r -> FloatRect(r.left, r.top, r.right, r.bottom) } } else emptyList()
    return RawCursorAnchorData(
        values, localBounds, info.insertionMarkerHorizontal, info.insertionMarkerTop,
        info.insertionMarkerBaseline, info.insertionMarkerBottom, info.insertionMarkerFlags, localLines, true,
    )
}

internal fun isPasswordInputType(inputType: Int): Boolean =
    (inputType and (InputType.TYPE_MASK_CLASS or InputType.TYPE_MASK_VARIATION)) in setOf(
        InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD,
        InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD,
        InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD,
        InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD,
    )

private fun readAutofillIdMeta(info: EditorInfo): Pair<Boolean?, Boolean?> {
    if (Build.VERSION.SDK_INT < 36) return null to null
    val id = runCatching { EditorInfo::class.java.getMethod("getAutofillId").invoke(info) }.getOrNull() ?: return false to null
    return true to runCatching { id.javaClass.getMethod("isVirtual").invoke(id) as? Boolean }.getOrNull()
}

internal class ImeSessionIdGenerator {
    private val gen = AtomicLong()
    fun next(packageName: String?, fieldId: Int, fieldName: String?, inputType: Int, imeOptions: Int): String? {
        val g = gen.incrementAndGet()
        if (packageName.isNullOrBlank()) return null
        val digest = MessageDigest.getInstance("SHA-256")
            .digest("$packageName|$fieldId|${fieldName.orEmpty()}|$inputType|$imeOptions|$g".toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
        return "ime|${digest.take(24)}"
    }
}

private val processImeSessionIds = ImeSessionIdGenerator()

/** 自有零 UI 输入法：commitText 字面注入（绕开预测引擎）与 CursorAnchorInfo 几何观测。 */
class GatewayIme : InputMethodService() {
    override fun onStartInput(attribute: EditorInfo?, restarting: Boolean) {
        super.onStartInput(attribute, restarting)
        val focusedId = attribute?.let { processImeSessionIds.next(it.packageName, it.fieldId, it.fieldName, it.inputType, it.imeOptions) }
        ImeBridge.startSession(
            focusedId, attribute?.packageName?.toString(),
            attribute?.let {
                val (afPresent, afVirtual) = readAutofillIdMeta(it)
                val handwriting = if (Build.VERSION.SDK_INT >= 34) runCatching { it.supportedHandwritingGestures.isNotEmpty() }.getOrNull() else null
                ImeEditorContract(it.inputType, it.imeOptions, it.actionId, it.actionLabel?.toString(), it.fieldId, afPresent, afVirtual, handwriting)
            },
        ) { currentInputConnection }
    }

    override fun onFinishInput() { ImeBridge.finishSession(); super.onFinishInput() }
    override fun onUpdateCursorAnchorInfo(info: CursorAnchorInfo?) { super.onUpdateCursorAnchorInfo(info); ImeBridge.observeCursorAnchorInfo(currentInputConnection, info) }
    override fun onEvaluateInputViewShown(): Boolean { super.onEvaluateInputViewShown(); return false }
}

data class ImeSessionIdentity(val id: String, val packageName: String?, val connected: Boolean, val generation: Long = 0L) {
    fun belongsTo(expectedPackage: String): Boolean = connected && packageName == expectedPackage
}

internal sealed interface EditorOriginResult {
    data class Available(val point: PointF) : EditorOriginResult
    enum class Unavailable : EditorOriginResult { NO_INPUT_TARGET, CONTEXT_CHANGED, NO_VERIFIED_GEOMETRY, REQUEST_FAILED, TIMEOUT, UNSUPPORTED_API }
}

internal sealed interface CursorAnchorProbeResult {
    data class Received(val geometry: ScreenCursorAnchorGeometry?, val requestMode: CursorUpdateRequestMode, val filteredAccepted: Boolean?, val legacyAccepted: Boolean?) : CursorAnchorProbeResult
    data class Declined(val filteredAccepted: Boolean?, val legacyAccepted: Boolean) : CursorAnchorProbeResult
    enum class Rejected : CursorAnchorProbeResult { NO_INPUT_TARGET, INPUT_TYPE_NULL, SENSITIVE_FIELD, CONTEXT_CHANGED, BUSY }
}

enum class EnterStrategy { EDITOR_ACTION, KEY_EVENT }

data class ImeEditorContract(
    val inputType: Int,
    val imeOptions: Int,
    val actionId: Int,
    val actionLabel: String?,
    val fieldId: Int = 0,
    val autofillIdPresent: Boolean? = null,
    val autofillIdVirtual: Boolean? = null,
    val hasSupportedHandwritingGestures: Boolean? = null,
) {
    val actionCode: Int get() = imeOptions and EditorInfo.IME_MASK_ACTION
    val noEnterAction: Boolean get() = (imeOptions and EditorInfo.IME_FLAG_NO_ENTER_ACTION) != 0
    val multiLine: Boolean get() = (inputType and (InputType.TYPE_TEXT_FLAG_MULTI_LINE or InputType.TYPE_TEXT_FLAG_IME_MULTI_LINE)) != 0
    val enterStrategy: EnterStrategy get() =
        if (noEnterAction || actionCode == EditorInfo.IME_ACTION_NONE || actionCode == EditorInfo.IME_ACTION_UNSPECIFIED) EnterStrategy.KEY_EVENT
        else EnterStrategy.EDITOR_ACTION

    fun describe(): String = "action=${actionName()},multiLine=$multiLine,noEnterAction=$noEnterAction,inputType=0x%08x,imeOptions=0x%08x".format(inputType, imeOptions)

    fun actionName(): String = when (actionCode) {
        EditorInfo.IME_ACTION_UNSPECIFIED -> "unspecified"; EditorInfo.IME_ACTION_NONE -> "none"
        EditorInfo.IME_ACTION_GO -> "go"; EditorInfo.IME_ACTION_SEARCH -> "search"
        EditorInfo.IME_ACTION_SEND -> "send"; EditorInfo.IME_ACTION_NEXT -> "next"
        EditorInfo.IME_ACTION_DONE -> "done"; EditorInfo.IME_ACTION_PREVIOUS -> "previous"
        else -> "unknown($actionCode)"
    }
}

internal data class EditorBoundsSample(val fieldId: Int, val bounds: RectF)

@RequiresApi(34)
private fun CursorAnchorInfo.screenEditorBounds(): RectF? {
    val src = editorBoundsInfo?.editorBounds ?: return null
    fun RectF.valid() = left.isFinite() && top.isFinite() && right.isFinite() && bottom.isFinite() && left < right && top < bottom
    if (!src.valid()) return null
    val m = matrix
    if (!m.isAffine || !m.invert(Matrix())) return null
    return RectF(src).also(m::mapRect).takeIf { it.valid() }
}

/** 网关进程内 IME 桥：字面提交、契约感知 Enter、CursorAnchorInfo 采集。 */
object ImeBridge {
    private val sessionLock = Any()
    private val sessionGen = AtomicLong(0L)
    private var currentGen = 0L

    private data class PendingBounds(val session: ImeSessionIdentity, val connection: InputConnection, val result: CompletableFuture<EditorBoundsSample?>)
    private class PendingCursorAnchor(
        val session: ImeSessionIdentity,
        val connection: InputConnection,
        val result: CompletableFuture<CursorAnchorProbeResult>,
        var requestMode: CursorUpdateRequestMode,
        var filteredAccepted: Boolean?,
        var legacyAccepted: Boolean?,
        val rawExtractor: (CursorAnchorInfo) -> RawCursorAnchorData?,
    )

    private var pendingBounds: PendingBounds? = null
    private var pendingCursorAnchor: PendingCursorAnchor? = null
    @Volatile var active: Boolean = false; private set
    @Volatile private var connection: (() -> InputConnection?)? = null
    @Volatile var focusedInputId: String? = null; private set
    @Volatile var sessionPackage: String? = null; private set
    @Volatile var editorContract: ImeEditorContract? = null; private set
    @Volatile var lastEnterChannel: String? = null; private set

    internal fun startSession(focusedInputId: String?, sessionPackage: String?, editorContract: ImeEditorContract?, connection: () -> InputConnection?) {
        synchronized(sessionLock) {
            currentGen = sessionGen.incrementAndGet()
            this.connection = connection; this.focusedInputId = focusedInputId
            this.sessionPackage = sessionPackage; this.editorContract = editorContract; active = true
            discardPending()
        }
    }

    internal fun finishSession() {
        synchronized(sessionLock) {
            currentGen = sessionGen.incrementAndGet()
            active = false; focusedInputId = null; sessionPackage = null; editorContract = null; connection = null
            discardPending()
        }
    }

    fun session(): ImeSessionIdentity? = synchronized(sessionLock) {
        if (!active) return null
        val id = focusedInputId ?: return null
        ImeSessionIdentity(id, sessionPackage, connection?.invoke() != null, currentGen)
    }

    private fun ic(): InputConnection? = if (active) connection?.invoke() else null

    private fun discardPending() {
        pendingBounds?.also { pendingBounds = null }?.result?.complete(null)
        pendingCursorAnchor?.also { pendingCursorAnchor = null }?.result?.complete(CursorAnchorProbeResult.Rejected.CONTEXT_CHANGED)
    }

    @RequiresApi(34)
    internal fun requestEditorBounds(expected: ImeSessionIdentity, executor: Executor): CompletableFuture<EditorBoundsSample?> {
        val result = CompletableFuture<EditorBoundsSample?>()
        executor.execute {
            val err = try {
                val c = synchronized(sessionLock) {
                    val cur = ic(); val type = editorContract?.inputType ?: InputType.TYPE_NULL
                    if (cur == null || result.isDone || pendingBounds != null || pendingCursorAnchor != null ||
                        type == InputType.TYPE_NULL || isPasswordInputType(type) || session() != expected
                    ) null else cur.also { pendingBounds = PendingBounds(expected, it, result) }
                }
                if (c?.requestCursorUpdates(InputConnection.CURSOR_UPDATE_IMMEDIATE, InputConnection.CURSOR_UPDATE_FILTER_EDITOR_BOUNDS) == true) return@execute
                null
            } catch (e: RuntimeException) { e }
            synchronized(sessionLock) { if (pendingBounds?.result === result) pendingBounds = null }
            if (err == null) result.complete(null) else result.completeExceptionally(err)
        }
        return result
    }

    internal fun requestCursorAnchor(
        expected: ImeSessionIdentity,
        executor: Executor,
        sdkInt: Int = Build.VERSION.SDK_INT,
        preferLegacyOnly: Boolean = false,
        rawExtractor: (CursorAnchorInfo) -> RawCursorAnchorData? = ::extractRawCursorAnchor,
    ): CompletableFuture<CursorAnchorProbeResult> {
        val result = CompletableFuture<CursorAnchorProbeResult>()
        result.whenComplete { _, _ -> synchronized(sessionLock) { if (pendingCursorAnchor?.result === result) pendingCursorAnchor = null } }
        executor.execute {
            var pending: PendingCursorAnchor? = null
            try {
                val useFiltered = !preferLegacyOnly && sdkInt >= 33
                val target = synchronized(sessionLock) {
                    if (result.isDone) return@execute
                    val reject = when {
                        session() != expected -> CursorAnchorProbeResult.Rejected.CONTEXT_CHANGED
                        editorContract == null -> CursorAnchorProbeResult.Rejected.NO_INPUT_TARGET
                        isPasswordInputType(editorContract!!.inputType) -> CursorAnchorProbeResult.Rejected.SENSITIVE_FIELD
                        editorContract!!.inputType == InputType.TYPE_NULL -> CursorAnchorProbeResult.Rejected.INPUT_TYPE_NULL
                        ic() == null -> CursorAnchorProbeResult.Rejected.NO_INPUT_TARGET
                        pendingBounds != null || pendingCursorAnchor != null -> CursorAnchorProbeResult.Rejected.BUSY
                        else -> null
                    }
                    if (reject != null) { result.complete(reject); return@execute }
                    val cur = ic()!!
                    PendingCursorAnchor(
                        expected, cur, result,
                        if (useFiltered) CursorUpdateRequestMode.FILTERED_2ARG else CursorUpdateRequestMode.LEGACY_1ARG,
                        if (useFiltered) true else null, if (useFiltered) null else true, rawExtractor,
                    ).also { pending = it; pendingCursorAnchor = it }
                    cur
                }
                if (useFiltered) {
                    if (callFilteredCursorUpdates(target, sdkInt >= 34)) return@execute
                    val canFallback = synchronized(sessionLock) {
                        val p = pending ?: return@synchronized false
                        if (result.isDone || pendingCursorAnchor !== p) return@synchronized false
                        if (session() != expected || ic() !== target) {
                            pendingCursorAnchor = null; result.complete(CursorAnchorProbeResult.Rejected.CONTEXT_CHANGED); return@synchronized false
                        }
                        p.filteredAccepted = false; p.requestMode = CursorUpdateRequestMode.LEGACY_1ARG; p.legacyAccepted = true; true
                    }
                    if (!canFallback) return@execute
                }
                if (target.requestCursorUpdates(InputConnection.CURSOR_UPDATE_IMMEDIATE)) return@execute
                synchronized(sessionLock) { if (pendingCursorAnchor === pending) pendingCursorAnchor = null }
                result.complete(CursorAnchorProbeResult.Declined(if (useFiltered) false else null, legacyAccepted = false))
            } catch (e: RuntimeException) {
                synchronized(sessionLock) { if (pending != null && pendingCursorAnchor === pending) pendingCursorAnchor = null }
                result.completeExceptionally(e)
            }
        }
        return result
    }

    @SuppressLint("NewApi", "InlinedApi")
    private fun callFilteredCursorUpdates(c: InputConnection, includeVisibleLines: Boolean): Boolean = c.requestCursorUpdates(
        InputConnection.CURSOR_UPDATE_IMMEDIATE,
        InputConnection.CURSOR_UPDATE_FILTER_EDITOR_BOUNDS or InputConnection.CURSOR_UPDATE_FILTER_INSERTION_MARKER or
            if (includeVisibleLines) InputConnection.CURSOR_UPDATE_FILTER_VISIBLE_LINE_BOUNDS else 0,
    )

    internal fun observeCursorAnchorInfo(connection: InputConnection?, info: CursorAnchorInfo?) = synchronized(sessionLock) {
        if (pendingBounds != null) {
            if (Build.VERSION.SDK_INT >= 34) observeEditorBoundsLocked(connection, info) else discardPending()
            return@synchronized
        }
        val t = pendingCursorAnchor ?: return@synchronized
        pendingCursorAnchor = null
        completeCursorAnchorLocked(t, connection) { info?.let(t.rawExtractor) }
    }

    internal fun observeCursorAnchorRaw(connection: InputConnection?, raw: RawCursorAnchorData?) = synchronized(sessionLock) {
        val t = pendingCursorAnchor ?: return@synchronized
        pendingCursorAnchor = null
        completeCursorAnchorLocked(t, connection) { raw }
    }

    private fun completeCursorAnchorLocked(t: PendingCursorAnchor, connection: InputConnection?, readRaw: () -> RawCursorAnchorData?) {
        if (t.result.isDone) return
        val contract = editorContract
        if (t.connection !== connection || ic() !== connection || session() != t.session || contract == null || contract.inputType == InputType.TYPE_NULL) {
            t.result.complete(CursorAnchorProbeResult.Rejected.CONTEXT_CHANGED); return
        }
        if (isPasswordInputType(contract.inputType)) { t.result.complete(CursorAnchorProbeResult.Rejected.SENSITIVE_FIELD); return }
        val geom = try { readRaw()?.let { transformCursorAnchor(it, contract.fieldId, t.requestMode) } } catch (_: RuntimeException) { null }
        t.result.complete(CursorAnchorProbeResult.Received(geom, t.requestMode, t.filteredAccepted, t.legacyAccepted))
    }

    @RequiresApi(34)
    internal fun observeEditorBounds(connection: InputConnection?, info: CursorAnchorInfo?) = synchronized(sessionLock) {
        observeEditorBoundsLocked(connection, info)
    }

    @RequiresApi(34)
    private fun observeEditorBoundsLocked(connection: InputConnection?, info: CursorAnchorInfo?) {
        val t = pendingBounds ?: return
        pendingBounds = null
        val sample = try {
            if (!t.result.isDone && t.connection === connection && ic() === connection && session() == t.session) {
                info?.screenEditorBounds()?.let { EditorBoundsSample(editorContract?.fieldId ?: 0, it) }
            } else null
        } catch (_: RuntimeException) { null }
        t.result.complete(sample)
    }

    internal fun requestEditorOrigin(expected: ImeSessionIdentity, executor: Executor): CompletableFuture<EditorOriginResult> {
        val result = CompletableFuture<EditorOriginResult>()
        executor.execute {
            try {
                val target = synchronized(sessionLock) {
                    if (session() != expected) { result.complete(EditorOriginResult.Unavailable.CONTEXT_CHANGED); return@execute }
                    if ((editorContract?.inputType ?: InputType.TYPE_NULL) == InputType.TYPE_NULL) null else ic()
                } ?: run { result.complete(EditorOriginResult.Unavailable.NO_INPUT_TARGET); return@execute }
                fun stillCurrent() = synchronized(sessionLock) { !result.isDone && session() == expected && ic() === target }
                EditorOriginProbe.request(target, executor, ::stillCurrent) { pt ->
                    result.complete(when {
                        !stillCurrent() -> EditorOriginResult.Unavailable.CONTEXT_CHANGED
                        pt == null -> EditorOriginResult.Unavailable.NO_VERIFIED_GEOMETRY
                        else -> EditorOriginResult.Available(pt)
                    })
                }
            } catch (e: RuntimeException) { result.completeExceptionally(e) }
        }
        return result
    }

    fun hasInputConnection(): Boolean = ic() != null

    internal fun matchesCommittedText(session: ImeSessionIdentity, expected: String): Boolean = synchronized(sessionLock) {
        if (!active || focusedInputId != session.id || sessionPackage != session.packageName) return false
        val c = ic() ?: return false
        val field = c.getExtractedText(ExtractedTextRequest().apply { hintMaxChars = expected.length + 1 }, 0) ?: return false
        field.startOffset == 0 && field.partialStartOffset == -1 && field.partialEndOffset == -1 &&
            field.selectionStart == expected.length && field.selectionEnd == expected.length &&
            field.text?.toString() == expected && c.getTextAfterCursor(1, 0)?.isEmpty() == true
    }

    fun commit(text: String, mode: String): Boolean = synchronized(sessionLock) {
        val c = ic() ?: return false
        c.beginBatchEdit()
        try {
            if (mode == "replace") c.performContextMenuAction(android.R.id.selectAll)
            c.commitText(text, 1)
        } finally { c.endBatchEdit() }
    }

    internal fun commitIfCurrentSession(expectedFocusedId: String, text: String, fastPrecondition: () -> Boolean): Boolean = synchronized(sessionLock) {
        if (!active || focusedInputId != expectedFocusedId || !fastPrecondition()) return false
        val c = connection?.invoke() ?: return false
        c.beginBatchEdit()
        try { c.performContextMenuAction(android.R.id.selectAll); c.commitText(text, 1) } finally { c.endBatchEdit() }
    }

    fun enter(): Boolean = synchronized(sessionLock) {
        val c = ic() ?: run { lastEnterChannel = "no_input_connection"; return false }
        val contract = editorContract
        if (contract != null && contract.enterStrategy == EnterStrategy.EDITOR_ACTION) {
            lastEnterChannel = "editor_action:${contract.actionName()}"
            return c.performEditorAction(contract.actionCode)
        }
        lastEnterChannel = if (contract == null) "key_event:no_contract" else "key_event"
        val now = SystemClock.uptimeMillis()
        fun ev(a: Int) = KeyEvent(now, now, a, KeyEvent.KEYCODE_ENTER, 0, 0, KeyCharacterMap.VIRTUAL_KEYBOARD, 0, KeyEvent.FLAG_SOFT_KEYBOARD or KeyEvent.FLAG_KEEP_TOUCH_MODE)
        c.sendKeyEvent(ev(KeyEvent.ACTION_DOWN)) && c.sendKeyEvent(ev(KeyEvent.ACTION_UP))
    }

    fun editorContractSummary(): String? = editorContract?.describe()

    fun deleteBack(count: Int): Boolean = synchronized(sessionLock) { ic()?.deleteSurroundingText(count, 0) ?: false }
}
