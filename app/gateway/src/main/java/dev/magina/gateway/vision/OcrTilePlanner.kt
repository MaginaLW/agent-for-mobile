package dev.magina.gateway.vision

import dev.magina.gateway.a11y.AppWindowSlice
import dev.magina.gateway.a11y.IntRect
import dev.magina.gateway.a11y.WindowTopology

internal const val TILED_OCR_MIN_LONG_EDGE_PX = 1600
internal const val TILED_OCR_MAX_TILE_HEIGHT_PX = 1400
internal const val TILED_OCR_OVERLAP_PX = 80
internal const val TILED_OCR_MIN_EDGE_PX = 32

internal data class OcrTile(
    val windowId: Int,
    val crop: IntRect,
    val ownTop: Int,
    val ownBottom: Int,
    val ownBottomInclusive: Boolean,
) {
    fun ownsCenterY(screenCenterY: Int): Boolean =
        if (ownBottomInclusive) screenCenterY in ownTop..ownBottom
        else screenCenterY >= ownTop && screenCenterY < ownBottom
}

internal data class TileOcrLine(val text: String, val conf: Float, val bounds: IntRect)

/** 同应用多窗按 3/4 均分 a11y 元素预算，为稀疏窗 OCR 留足槽位。 */
internal fun appWindowElementCap(topology: WindowTopology, appWindowCount: Int, maxElements: Int): Int {
    if (maxElements <= 0) return 0
    if (topology != WindowTopology.SAME_APP_MULTI || appWindowCount <= 1) return maxElements
    return (maxElements.toLong() * 3L / 4L / appWindowCount.toLong()).toInt().coerceAtLeast(1)
}

internal fun sparseWindowIds(slices: List<AppWindowSlice>, fgCountByWin: Map<Int, Int>, threshold: Int): Set<Int> =
    slices.filter { it.hasPositiveArea && (fgCountByWin[it.windowId] ?: 0) < threshold }.map { it.windowId }.toSet()

/** 大屏同应用多窗分窗切片 OCR 计划；高度 >1400px 沿中线切两片，80px 重叠且归属带互不相交。 */
internal fun planOcrTiles(
    topology: WindowTopology,
    sparseSlices: List<AppWindowSlice>,
    fullWidth: Int,
    fullHeight: Int,
    imeTop: Int,
): List<OcrTile> {
    if (topology != WindowTopology.SAME_APP_MULTI || fullWidth <= 0 || fullHeight <= 0 ||
        maxOf(fullWidth, fullHeight) <= TILED_OCR_MIN_LONG_EDGE_PX
    ) return emptyList()
    val visibleBottom = if (imeTop in 1 until fullHeight) imeTop else fullHeight
    if (visibleBottom < TILED_OCR_MIN_EDGE_PX) return emptyList()

    val out = ArrayList<OcrTile>()
    val ordered = sparseSlices.filter { it.hasPositiveArea }
        .sortedWith(compareBy<AppWindowSlice> { it.left }.thenBy { it.top }.thenBy { it.windowId })
    for (s in ordered) {
        val l = s.left.coerceIn(0, fullWidth)
        val t = s.top.coerceIn(0, visibleBottom)
        val clipped = IntRect(l, t, s.right.coerceIn(l, fullWidth), s.bottom.coerceIn(t, visibleBottom))
        if (clipped.width < TILED_OCR_MIN_EDGE_PX || clipped.height < TILED_OCR_MIN_EDGE_PX) continue
        if (clipped.height <= TILED_OCR_MAX_TILE_HEIGHT_PX) {
            out += OcrTile(s.windowId, clipped, clipped.top, clipped.bottom, ownBottomInclusive = true)
        } else {
            val midY = clipped.top + clipped.height / 2
            val topCrop = IntRect(clipped.left, clipped.top, clipped.right, (midY + TILED_OCR_OVERLAP_PX).coerceAtMost(clipped.bottom))
            val botCrop = IntRect(clipped.left, (midY - TILED_OCR_OVERLAP_PX).coerceAtLeast(clipped.top), clipped.right, clipped.bottom)
            if (topCrop.height >= TILED_OCR_MIN_EDGE_PX) out += OcrTile(s.windowId, topCrop, clipped.top, midY, false)
            if (botCrop.height >= TILED_OCR_MIN_EDGE_PX) out += OcrTile(s.windowId, botCrop, midY, clipped.bottom, true)
        }
    }
    return out
}

internal fun offsetAndFilterTileLines(tile: OcrTile, tileLines: List<TileOcrLine>): List<TileOcrLine> =
    tileLines.mapNotNull { line ->
        val box = IntRect(
            line.bounds.left + tile.crop.left, line.bounds.top + tile.crop.top,
            line.bounds.right + tile.crop.left, line.bounds.bottom + tile.crop.top,
        )
        if (tile.ownsCenterY(box.centerY)) line.copy(bounds = box) else null
    }

internal fun buildOcrCacheSignature(topology: WindowTopology, sparseSlices: List<AppWindowSlice>, imeTop: Int): String {
    val parts = sparseSlices.filter { it.hasPositiveArea }
        .sortedWith(compareBy<AppWindowSlice> { it.left }.thenBy { it.top }.thenBy { it.windowId })
        .joinToString(";") { "${it.windowId}:${it.left},${it.top},${it.right},${it.bottom}" }
    return "${topology.wireName}|ime=$imeTop|$parts"
}
