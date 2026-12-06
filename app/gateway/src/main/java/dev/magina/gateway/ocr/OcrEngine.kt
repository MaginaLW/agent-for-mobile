package dev.magina.gateway.ocr

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.ColorMatrix
import android.graphics.ColorMatrixColorFilter
import android.graphics.Paint
import android.graphics.Rect
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.chinese.ChineseTextRecognizerOptions
import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.core.TextNorm
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import kotlin.math.pow
import kotlin.math.roundToInt

/** L5 视觉通道 OCR 端（ML Kit 中文 bundled 版，常驻热模型）。 */
object OcrEngine {

    data class OcrLine(val text: String, val conf: Float, val bounds: Rect)

    const val MIN_CONF = 0.5f
    private const val CONTRAST_BOOST = 1.8f
    private const val GAMMA = 0.6f
    private const val SAME_REGION_IOU = 0.5
    private const val SAME_REGION_CONTAINMENT = 0.8
    private const val SAME_REGION_NESTED_MIN_IOU = 0.25

    private val client by lazy {
        TextRecognition.getClient(ChineseTextRecognizerOptions.Builder().build())
    }

    /** 原图 + 对比度增强双跑，按同区域最高置信度合并。 */
    fun recognize(bmp: Bitmap, minConf: Float = MIN_CONF): List<OcrLine> =
        mergeByBestConfidence(
            recognizePass(bmp, minConf, enhanced = false),
            recognizePass(bmp, minConf, enhanced = true),
        )

    /** 单通道 OCR；增强临时位图的回收绑定到 ML Kit Task 完成回调，杜绝超时/中断 UAF。 */
    fun recognizePass(bmp: Bitmap, minConf: Float = MIN_CONF, enhanced: Boolean = false): List<OcrLine> {
        if (!enhanced) return recognizeOnce(bmp, minConf, ownedRecycleTarget = null)
        val enhancedBmp = contrastEnhanced(bmp)
        return recognizeOnce(enhancedBmp, minConf, ownedRecycleTarget = enhancedBmp.takeIf { it !== bmp })
    }

    private fun recognizeOnce(
        bmp: Bitmap,
        minConf: Float,
        ownedRecycleTarget: Bitmap? = null,
    ): List<OcrLine> {
        val fut = CompletableFuture<List<OcrLine>>()
        val task = try {
            client.process(InputImage.fromBitmap(bmp, 0))
        } catch (t: Throwable) {
            if (ownedRecycleTarget != null && !ownedRecycleTarget.isRecycled) ownedRecycleTarget.recycle()
            throw t
        }
        task.addOnSuccessListener { text ->
            val out = ArrayList<OcrLine>()
            for (block in text.textBlocks) for (line in block.lines) {
                val b = line.boundingBox ?: continue
                val t = line.text.trim()
                if (t.isNotEmpty() && line.confidence >= minConf) out.add(OcrLine(t, line.confidence, Rect(b)))
            }
            fut.complete(out)
        }.addOnFailureListener { fut.completeExceptionally(it) }
            .addOnCompleteListener {
                if (ownedRecycleTarget != null && !ownedRecycleTarget.isRecycled) ownedRecycleTarget.recycle()
            }
        return try {
            fut.get(10, TimeUnit.SECONDS)
        } catch (e: ExecutionException) {
            throw GatewayError(
                ErrorCode.E_INTERNAL, "OCR 识别失败：${e.cause?.message}", channel = "vision",
                fallback = "screen_capture(reason=low_confidence) 交大脑目检",
            )
        } catch (_: TimeoutException) {
            throw GatewayError(ErrorCode.E_TIMEOUT, "OCR 10s 未返回", channel = "vision", retryable = true)
        }
    }

    private val enhancementLut: IntArray by lazy {
        IntArray(256) { i ->
            val gammaCorrected = 255.0 * (i / 255.0).pow(GAMMA.toDouble())
            ((gammaCorrected - 128.0) * CONTRAST_BOOST + 128.0).roundToInt().coerceIn(0, 255)
        }
    }

    /** 灰度化 + 伽马校正 + 对比度拉伸，提升深色模式灰底灰字可读性。 */
    private fun contrastEnhanced(bmp: Bitmap): Bitmap {
        val grayscale = Bitmap.createBitmap(bmp.width, bmp.height, Bitmap.Config.ARGB_8888)
        Canvas(grayscale).drawBitmap(
            bmp, 0f, 0f,
            Paint().apply { colorFilter = ColorMatrixColorFilter(ColorMatrix().apply { setSaturation(0f) }) },
        )
        val pixels = IntArray(grayscale.width * grayscale.height)
        grayscale.getPixels(pixels, 0, grayscale.width, 0, 0, grayscale.width, grayscale.height)
        for (i in pixels.indices) {
            val level = enhancementLut[(pixels[i] ushr 16) and 0xFF]
            pixels[i] = (pixels[i] and 0xFF000000.toInt()) or (level shl 16) or (level shl 8) or level
        }
        grayscale.setPixels(pixels, 0, grayscale.width, 0, 0, grayscale.width, grayscale.height)
        return grayscale
    }

    internal fun mergeByBestConfidence(base: List<OcrLine>, extra: List<OcrLine>): List<OcrLine> {
        val merged = base.toMutableList()
        for (candidate in extra) {
            val idx = merged.indexOfFirst {
                it.text == candidate.text && isSameRegionRect(
                    it.bounds.left, it.bounds.top, it.bounds.right, it.bounds.bottom,
                    candidate.bounds.left, candidate.bounds.top, candidate.bounds.right, candidate.bounds.bottom,
                )
            }
            when {
                idx < 0 -> merged.add(candidate)
                candidate.conf > merged[idx].conf -> merged[idx] = candidate
            }
        }
        return merged
    }

    /** 同区域判定：高 IoU，或嵌套包含占比达标且较大框中心落于较小框内（防偏心长框误吞邻钮）。 */
    internal fun isSameRegionRect(
        aLeft: Int, aTop: Int, aRight: Int, aBottom: Int,
        bLeft: Int, bTop: Int, bRight: Int, bBottom: Int,
    ): Boolean {
        val iou = overlapRatio(aLeft, aTop, aRight, aBottom, bLeft, bTop, bRight, bBottom)
        if (iou >= SAME_REGION_IOU) return true
        if (iou < SAME_REGION_NESTED_MIN_IOU) return false
        if (containmentRatio(aLeft, aTop, aRight, aBottom, bLeft, bTop, bRight, bBottom) < SAME_REGION_CONTAINMENT) {
            return false
        }
        val aArea = (aRight.toDouble() - aLeft.toDouble()) * (aBottom.toDouble() - aTop.toDouble())
        val bArea = (bRight.toDouble() - bLeft.toDouble()) * (bBottom.toDouble() - bTop.toDouble())
        val aLarger = aArea >= bArea
        val lCX2 = if (aLarger) aLeft.toLong() + aRight.toLong() else bLeft.toLong() + bRight.toLong()
        val lCY2 = if (aLarger) aTop.toLong() + aBottom.toLong() else bTop.toLong() + bBottom.toLong()
        val sL2 = (if (aLarger) bLeft.toLong() else aLeft.toLong()) * 2L
        val sR2 = (if (aLarger) bRight.toLong() else aRight.toLong()) * 2L
        val sT2 = (if (aLarger) bTop.toLong() else aTop.toLong()) * 2L
        val sB2 = (if (aLarger) bBottom.toLong() else aBottom.toLong()) * 2L
        return lCX2 in sL2..sR2 && lCY2 in sT2..sB2
    }

    private fun rectAreas(
        aLeft: Int, aTop: Int, aRight: Int, aBottom: Int,
        bLeft: Int, bTop: Int, bRight: Int, bBottom: Int,
    ): Triple<Double, Double, Double>? {
        if (aRight <= aLeft || aBottom <= aTop || bRight <= bLeft || bBottom <= bTop) return null
        val iw = (minOf(aRight, bRight).toLong() - maxOf(aLeft, bLeft).toLong()).coerceAtLeast(0L)
        val ih = (minOf(aBottom, bBottom).toLong() - maxOf(aTop, bTop).toLong()).coerceAtLeast(0L)
        val aArea = (aRight.toDouble() - aLeft.toDouble()) * (aBottom.toDouble() - aTop.toDouble())
        val bArea = (bRight.toDouble() - bLeft.toDouble()) * (bBottom.toDouble() - bTop.toDouble())
        return Triple(iw.toDouble() * ih.toDouble(), aArea, bArea)
    }

    internal fun containmentRatio(
        aLeft: Int, aTop: Int, aRight: Int, aBottom: Int,
        bLeft: Int, bTop: Int, bRight: Int, bBottom: Int,
    ): Double {
        val (inter, aArea, bArea) = rectAreas(aLeft, aTop, aRight, aBottom, bLeft, bTop, bRight, bBottom) ?: return 0.0
        val minArea = minOf(aArea, bArea)
        return if (minArea > 0.0) inter / minArea else 0.0
    }

    internal fun overlapRatio(
        aLeft: Int, aTop: Int, aRight: Int, aBottom: Int,
        bLeft: Int, bTop: Int, bRight: Int, bBottom: Int,
    ): Double {
        val (inter, aArea, bArea) = rectAreas(aLeft, aTop, aRight, aBottom, bLeft, bTop, bRight, bBottom) ?: return 0.0
        val union = aArea + bArea - inter
        return if (union > 0.0) inter / union else 0.0
    }

    fun norm(s: String): String = TextNorm.ocr(s)
}
