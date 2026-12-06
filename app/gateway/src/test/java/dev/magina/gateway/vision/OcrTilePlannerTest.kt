package dev.magina.gateway.vision

import dev.magina.gateway.a11y.AppWindowSlice
import dev.magina.gateway.a11y.IntRect
import dev.magina.gateway.a11y.WindowTopology
import dev.magina.gateway.ocr.OcrEngine
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class OcrTilePlannerTest {
    private val pkg = "com.tencent.mm"
    private val left = AppWindowSlice(358, pkg, 0, 0, 923, 1968)
    private val right = AppWindowSlice(384, pkg, 927, 0, 2800, 1968)
    private val slices = listOf(left, right)

    @Test
    fun `single-window phones, non-multi topologies, and small screens bypass tiled ocr`() {
        assertEquals(0.5f, OcrEngine.MIN_CONF, 0f)
        assertTrue(planOcrTiles(WindowTopology.SINGLE, listOf(AppWindowSlice(1, pkg, 0, 0, 1260, 2800)), 1260, 2800, Int.MAX_VALUE).isEmpty())
        assertTrue(planOcrTiles(WindowTopology.NONE, slices, 2800, 1968, Int.MAX_VALUE).isEmpty())
        assertTrue(planOcrTiles(WindowTopology.CROSS_OR_UNKNOWN_MULTI, slices, 2800, 1968, Int.MAX_VALUE).isEmpty())
        val small = listOf(AppWindowSlice(10, pkg, 0, 0, 560, 900), AppWindowSlice(20, pkg, 580, 0, 1600, 900))
        assertTrue(planOcrTiles(WindowTopology.SAME_APP_MULTI, small, 1600, 900, Int.MAX_VALUE).isEmpty())
    }

    @Test
    fun `PA2553 hidden and visible IME plan exact tiles and seam overlap deduplicates at midY`() {
        val tiles = planOcrTiles(WindowTopology.SAME_APP_MULTI, slices, 2800, 1968, Int.MAX_VALUE)
        assertEquals(listOf(
            OcrTile(358, IntRect(0, 0, 923, 1064), 0, 984, false),
            OcrTile(358, IntRect(0, 904, 923, 1968), 984, 1968, true),
            OcrTile(384, IntRect(927, 0, 2800, 1064), 0, 984, false),
            OcrTile(384, IntRect(927, 904, 2800, 1968), 984, 1968, true),
        ), tiles)

        val imeTiles = planOcrTiles(WindowTopology.SAME_APP_MULTI, slices, 2800, 1968, 1187)
        assertEquals(listOf(
            OcrTile(358, IntRect(0, 0, 923, 1187), 0, 1187, true),
            OcrTile(384, IntRect(927, 0, 2800, 1187), 0, 1187, true),
        ), imeTiles)

        val rightTop = tiles[2]; val rightBottom = tiles[3]
        val keptTop = offsetAndFilterTileLines(rightTop, listOf(
            TileOcrLine("标题", 0.90f, IntRect(100, 80, 300, 124)),
            TileOcrLine("接缝上方", 0.88f, IntRect(100, 940, 400, 980)),
            TileOcrLine("正好压线", 0.87f, IntRect(100, 964, 400, 1004)),
            TileOcrLine("接缝下方", 0.86f, IntRect(100, 990, 400, 1030)),
        ))
        val keptBottom = offsetAndFilterTileLines(rightBottom, listOf(
            TileOcrLine("接缝上方", 0.88f, IntRect(100, 36, 400, 76)),
            TileOcrLine("正好压线", 0.87f, IntRect(100, 60, 400, 100)),
            TileOcrLine("接缝下方", 0.86f, IntRect(100, 86, 400, 126)),
            TileOcrLine("发送", 0.71f, IntRect(1600, 936, 1720, 974)),
        ))
        assertEquals(listOf("标题", "接缝上方"), keptTop.map { it.text })
        assertEquals(listOf("正好压线", "接缝下方", "发送"), keptBottom.map { it.text })
        assertEquals(IntRect(1027, 80, 1227, 124), keptTop[0].bounds)
        assertEquals(IntRect(1027, 964, 1327, 1004), keptBottom[0].bounds)
        assertEquals(IntRect(2527, 1840, 2647, 1878), keptBottom[2].bounds)
        assertFalse(rightTop.ownsCenterY(984)); assertTrue(rightBottom.ownsCenterY(984))
    }

    @Test
    fun `per-window sparsity, cache signature, and appWindowElementCap preserve sparse-pane OCR budget`() {
        val sparseIds = sparseWindowIds(slices, mapOf(384 to 12), threshold = 5)
        assertEquals(setOf(358), sparseIds)
        val leftTiles = planOcrTiles(WindowTopology.SAME_APP_MULTI, slices.filter { it.windowId in sparseIds }, 2800, 1968, Int.MAX_VALUE)
        assertEquals(2, leftTiles.size); assertTrue(leftTiles.all { it.windowId == 358 })
        assertTrue(sparseWindowIds(slices, mapOf(358 to 5, 384 to 12), threshold = 5).isEmpty())

        val sigAll = buildOcrCacheSignature(WindowTopology.SAME_APP_MULTI, slices, Int.MAX_VALUE)
        assertEquals(sigAll, buildOcrCacheSignature(WindowTopology.SAME_APP_MULTI, listOf(right, left), Int.MAX_VALUE))
        assertNotEquals(sigAll, buildOcrCacheSignature(WindowTopology.SAME_APP_MULTI, slices, 1187))
        assertNotEquals(sigAll, buildOcrCacheSignature(WindowTopology.SAME_APP_MULTI, listOf(left), Int.MAX_VALUE))

        assertEquals(200, appWindowElementCap(WindowTopology.SINGLE, 1, 200))
        assertEquals(200, appWindowElementCap(WindowTopology.NONE, 0, 200))
        assertEquals(200, appWindowElementCap(WindowTopology.CROSS_OR_UNKNOWN_MULTI, 2, 200))
        assertEquals(400, appWindowElementCap(WindowTopology.SAME_APP_MULTI, 1, 400))
        assertEquals(150, appWindowElementCap(WindowTopology.SAME_APP_MULTI, 2, 400))
        assertEquals(75, appWindowElementCap(WindowTopology.SAME_APP_MULTI, 2, 200))
        assertEquals(100, appWindowElementCap(WindowTopology.SAME_APP_MULTI, 3, 400))
        assertEquals(1, appWindowElementCap(WindowTopology.SAME_APP_MULTI, 2, 1))
        assertEquals(0, appWindowElementCap(WindowTopology.SAME_APP_MULTI, 2, 0))
        assertEquals(0, appWindowElementCap(WindowTopology.SAME_APP_MULTI, 2, -10))
    }
}
