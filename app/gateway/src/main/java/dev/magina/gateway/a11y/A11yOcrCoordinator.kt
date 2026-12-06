package dev.magina.gateway.a11y

import android.graphics.Bitmap
import android.graphics.Rect
import android.os.SystemClock
import android.util.Base64
import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.ocr.OcrEngine
import dev.magina.gateway.vision.TileOcrLine
import dev.magina.gateway.vision.buildOcrCacheSignature
import dev.magina.gateway.vision.offsetAndFilterTileLines
import dev.magina.gateway.vision.planOcrTiles
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.concurrent.atomic.AtomicLong

/** OCR 置信度与读回裁剪常量（动作级严格高于页面识别级）。 */
internal const val MIN_ACTION_OCR_CONFIDENCE = 0.65f
internal const val MIN_RECOGNITION_OCR_CONFIDENCE = 0.45f
internal const val INPUT_BAR_READBACK_HEIGHT_PX = 260
internal const val MIN_OCR_EDGE_PX = 32

internal data class VisionCapture<T>(val generation: Long, val payload: T, val revision: Long = 0)

/** 强制新鲜截图会话：同一张新截图既提供独立 generation 元数据，也供可选 OCR 消费，revision 漂移即 stale。 */
internal class FreshVisionSession<T>(
    private val capture: () -> T,
    private val currentRevision: () -> Long,
) {
    private val generation = AtomicLong(0)
    private var activeCapture: VisionCapture<T>? = null

    @Synchronized
    fun <R> withFreshCapture(snapshot: () -> R): R {
        check(activeCapture == null) { "fresh vision session must not be nested" }
        activeCapture = captureStable()
        return try {
            val result = snapshot()
            if (currentRevision() != activeCapture!!.revision) throw staleVision()
            result
        } finally {
            activeCapture = null
        }
    }

    @Synchronized fun current(): VisionCapture<T>? = activeCapture
    @Synchronized fun captureForOcr(): VisionCapture<T> = activeCapture ?: captureStable()

    private fun captureStable(): VisionCapture<T> {
        val before = currentRevision()
        val payload = capture()
        val after = currentRevision()
        if (before != after) throw staleVision()
        return VisionCapture(generation.incrementAndGet(), payload, after)
    }

    private fun staleVision() = GatewayError(
        ErrorCode.E_STALE_REF, "截图或快照组装期间页面 revision 已变化", channel = "vision", retryable = true,
    )
}

/** L5 整屏切片 OCR 缓存、单通道+惰性 2x 区域直读与受控截图编码。 */
internal class A11yOcrCoordinator(
    private val freshVisionSession: FreshVisionSession<Bitmap>,
    private val captureRawBitmap: () -> Bitmap,
    private val captureRetriedBitmap: () -> Bitmap,
    private val currentRevision: () -> Long,
    private val currentImeTop: () -> Int,
    private val currentBottomInset: () -> Int,
    private val displayMetrics: () -> android.util.DisplayMetrics,
) {
    data class OcrShot(
        val revision: Long, val at: Long, val generation: Long,
        val signature: String, val lines: List<OcrEngine.OcrLine>,
    )

    @Volatile private var cachedShot: OcrShot? = null
    @Volatile var forceFreshOcrOnce = false

    @Synchronized fun invalidateCache() { cachedShot = null }
    fun conf2(c: Float): Double = Math.round(c * 100.0) / 100.0

    @Synchronized
    fun ocrScreen(
        topology: WindowTopology = WindowTopology.SINGLE,
        sparseSlices: List<AppWindowSlice> = emptyList(),
    ): OcrShot {
        val r = currentRevision()
        val imeTop = currentImeTop()
        val sig = buildOcrCacheSignature(topology, sparseSlices, imeTop)
        if (!forceFreshOcrOnce) {
            cachedShot?.takeIf {
                it.revision == r && it.signature == sig && SystemClock.elapsedRealtime() - it.at < 2_000
            }?.let { return it }
        }
        val capture = freshVisionSession.captureForOcr()
        if (capture.revision != r) throw GatewayError(
            ErrorCode.E_STALE_REF, "OCR 截图与请求 revision 不一致", channel = "vision", retryable = true,
        )
        val full = capture.payload
        val tiles = planOcrTiles(topology, sparseSlices, full.width, full.height, imeTop)
        val lines = if (tiles.isNotEmpty()) {
            ArrayList<OcrEngine.OcrLine>().also { combined ->
                for (tile in tiles) {
                    val tileBmp = Bitmap.createBitmap(full, tile.crop.left, tile.crop.top, tile.crop.width, tile.crop.height)
                    val raw = try {
                        OcrEngine.recognize(tileBmp, OcrEngine.MIN_CONF).map {
                            TileOcrLine(it.text, it.conf, it.bounds.toIntRect())
                        }
                    } finally {
                        if (tileBmp !== full && !tileBmp.isRecycled) tileBmp.recycle()
                    }
                    offsetAndFilterTileLines(tile, raw).forEach { m ->
                        combined += OcrEngine.OcrLine(m.text, m.conf, Rect(m.bounds.left, m.bounds.top, m.bounds.right, m.bounds.bottom))
                    }
                }
            }
        } else {
            val page = if (imeTop in 1 until full.height) Bitmap.createBitmap(full, 0, 0, full.width, imeTop) else full
            try {
                OcrEngine.recognize(page, OcrEngine.MIN_CONF)
            } finally {
                if (page !== full && !page.isRecycled) page.recycle()
            }
        }
        return OcrShot(capture.revision, SystemClock.elapsedRealtime(), capture.generation, sig, lines)
            .also { cachedShot = it }
    }

    private fun ocrReadRegionOf(full: Bitmap, r: Rect, expected: String? = null): ReadbackResolution {
        val clipped = Rect(
            r.left.coerceAtLeast(0), r.top.coerceAtLeast(0),
            r.right.coerceAtMost(full.width), r.bottom.coerceAtMost(full.height),
        )
        if (r.width() <= 0 || r.height() <= 0 || clipped.width() <= 0 || clipped.height() <= 0) {
            return ReadbackResolution(null, false, null, null)
        }
        val piece = Bitmap.createBitmap(full, clipped.left, clipped.top, clipped.width(), clipped.height())
        var scaled2x: Bitmap? = null
        var safeToRecycle = false
        val allow2x = shouldUpsampleReadbackCrop(clipped.width(), clipped.height())

        fun runSinglePass(kind: ReadbackPassKind): List<ReadbackLine> {
            val use2x = kind == ReadbackPassKind.BASE_2X || kind == ReadbackPassKind.ENHANCED_2X
            val enhanced = kind == ReadbackPassKind.ENHANCED_1X || kind == ReadbackPassKind.ENHANCED_2X
            val bmp = if (use2x) {
                scaled2x ?: Bitmap.createScaledBitmap(piece, piece.width * 2, piece.height * 2, true).also { scaled2x = it }
            } else piece
            val div = if (use2x) 2 else 1
            return OcrEngine.recognizePass(bmp, 0.25f, enhanced = enhanced).map { l ->
                val b = l.bounds
                ReadbackLine(l.text, l.conf, b.left / div, b.top / div, b.right / div, b.bottom / div)
            }
        }

        return try {
            val res = if (expected != null) resolveExpectedReadback(expected, allow2x, ::runSinglePass)
            else resolveStandaloneReadback(allow2x, ::runSinglePass)
            safeToRecycle = true
            res
        } catch (e: GatewayError) {
            if (e.code == ErrorCode.E_INTERNAL) safeToRecycle = true
            throw e
        } finally {
            // 仅在 ML Kit 识别确切落幕时回收临时图，避免超时/中断在途异常触发 UAF
            if (safeToRecycle) {
                scaled2x?.takeIf { it !== piece && it !== full && !it.isRecycled }?.recycle()
                if (piece !== full && !piece.isRecycled) piece.recycle()
            }
        }
    }

    fun ocrReadRegion(bounds: Rect, expected: String? = null): String? {
        val full = captureRetriedBitmap()
        val m = bounds.height().coerceAtLeast(16)
        val r = Rect(
            (bounds.left - m).coerceAtLeast(0), (bounds.top - m).coerceAtLeast(0),
            (bounds.right + m).coerceAtMost(full.width), (bounds.bottom + m).coerceAtMost(full.height),
        )
        return ocrReadRegionOf(full, r, expected).text
    }

    fun ocrReadInputBarRegion(preferredBounds: Rect? = null, expected: String? = null): GatewayA11yService.InputBarReadback {
        val metrics = displayMetrics()
        val inset = currentBottomInset()
        val full = captureRetriedBitmap()
        val preferred = preferredBounds?.let { w ->
            Rect(w.left.coerceIn(0, full.width - 1), w.top.coerceIn(0, full.height - 1),
                w.right.coerceIn(1, full.width), w.bottom.coerceIn(1, full.height))
                .takeIf { it.width() >= MIN_OCR_EDGE_PX && it.height() >= MIN_OCR_EDGE_PX }
        }
        val region = preferred ?: Rect(
            (full.width * 0.06).toInt(), (full.height - INPUT_BAR_READBACK_HEIGHT_PX).coerceAtLeast(0),
            (full.width * 0.94).toInt(), full.height,
        )
        val res = ocrReadRegionOf(full, region, expected)
        return GatewayA11yService.InputBarReadback(
            text = res.text, region = region,
            screenWidth = full.width, screenHeight = full.height,
            metricsWidth = metrics.widthPixels, metricsHeight = metrics.heightPixels,
            bottomInset = inset,
            regionSource = if (preferred != null) "focused_bounds" else "bottom_band",
            pass = (res.matchedPass ?: res.diagnosticPass)?.wireName,
        )
    }

    fun screenshotPngBase64(region: Rect?): JSONObject {
        val full = captureRawBitmap()
        val cropped = if (region != null) {
            val r = Rect(
                region.left.coerceIn(0, full.width - 1), region.top.coerceIn(0, full.height - 1),
                region.right.coerceIn(1, full.width), region.bottom.coerceIn(1, full.height),
            )
            Bitmap.createBitmap(full, r.left, r.top, r.width(), r.height())
        } else full
        val bos = ByteArrayOutputStream()
        cropped.compress(Bitmap.CompressFormat.PNG, 90, bos)
        return JSONObject()
            .put("mime", "image/png").put("base64", Base64.encodeToString(bos.toByteArray(), Base64.NO_WRAP))
            .put("width", cropped.width).put("height", cropped.height)
            .put("offset", JSONArray(listOf(region?.left ?: 0, region?.top ?: 0)))
            .put("scale", 1.0).put("revision", currentRevision())
    }
}
