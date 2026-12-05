package dev.magina.gateway.ocr

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class OcrEngineTest {

    @Test
    fun `identical rects overlap completely`() {
        assertEquals(1.0, OcrEngine.overlapRatio(0, 0, 100, 50, 0, 0, 100, 50), 1e-9)
    }

    @Test
    fun `disjoint rects have zero overlap`() {
        assertEquals(0.0, OcrEngine.overlapRatio(0, 0, 10, 10, 20, 20, 30, 30), 1e-9)
    }

    @Test
    fun `touching but non-overlapping edges have zero overlap`() {
        assertEquals(0.0, OcrEngine.overlapRatio(0, 0, 10, 10, 10, 0, 20, 10), 1e-9)
    }

    @Test
    fun `partial overlap computes intersection over union`() {
        // a = [0,0]-[10,10] area 100; b = [5,5]-[15,15] area 100; intersection = [5,5]-[10,10] area 25.
        // union = 100 + 100 - 25 = 175; IoU = 25/175.
        val ratio = OcrEngine.overlapRatio(0, 0, 10, 10, 5, 5, 15, 15)
        assertEquals(25.0 / 175.0, ratio, 1e-9)
    }

    @Test
    fun `one rect fully containing another`() {
        // a = [0,0]-[20,20] area 400; b = [5,5]-[10,10] area 25, fully inside a.
        // intersection = 25; union = 400 + 25 - 25 = 400; IoU = 25/400.
        val ratio = OcrEngine.overlapRatio(0, 0, 20, 20, 5, 5, 10, 10)
        assertEquals(25.0 / 400.0, ratio, 1e-9)
    }

    @Test
    fun `zero area rect never overlaps`() {
        assertEquals(0.0, OcrEngine.overlapRatio(0, 0, 0, 0, 0, 0, 10, 10), 1e-9)
    }

    @Test
    fun `containmentRatio merges PA2553 nested send button boxes`() {
        // PA2553 微信右窗绿底「发送」钮实测双跑框：原图 [2674,1877,2750,1914] 与对比增强 [2651,1876,2789,1918]
        val iou = OcrEngine.overlapRatio(2674, 1877, 2750, 1914, 2651, 1876, 2789, 1918)
        val containment = OcrEngine.containmentRatio(2674, 1877, 2750, 1914, 2651, 1876, 2789, 1918)
        assertTrue(iou < 0.50)
        assertEquals(1.0, containment, 1e-9)
        assertTrue(OcrEngine.isSameRegionRect(2674, 1877, 2750, 1914, 2651, 1876, 2789, 1918))
    }

    @Test
    fun `giant enclosing rect with tiny IoU is not merged`() {
        // (0,0,20,20) 完全包住 (5,5,10,10)，但 IoU=25/400=0.0625 < 0.25，防止大框误吞正常小字框
        assertEquals(1.0, OcrEngine.containmentRatio(0, 0, 20, 20, 5, 5, 10, 10), 1e-9)
        assertFalse(OcrEngine.isSameRegionRect(0, 0, 20, 20, 5, 5, 10, 10))
    }

    @Test
    fun `adjacent non-overlapping boxes stay distinct`() {
        assertEquals(0.0, OcrEngine.containmentRatio(2650, 1876, 2730, 1918, 2732, 1876, 2812, 1918), 1e-9)
        assertFalse(OcrEngine.isSameRegionRect(2650, 1876, 2730, 1918, 2732, 1876, 2812, 1918))
    }

    @Test
    fun `low overlap boxes stay distinct`() {
        // [0,0,10,10] 与 [5,5,15,15] 交集 25 / minArea 100 = 0.25
        assertEquals(0.25, OcrEngine.containmentRatio(0, 0, 10, 10, 5, 5, 15, 15), 1e-9)
        assertFalse(OcrEngine.isSameRegionRect(0, 0, 10, 10, 5, 5, 15, 15))
    }

    @Test
    fun `high IoU nearly identical boxes still merge`() {
        assertTrue(OcrEngine.isSameRegionRect(0, 0, 100, 40, 5, 0, 105, 40))
    }

    @Test
    fun `zero area rect has zero containment and never merges`() {
        assertEquals(0.0, OcrEngine.containmentRatio(0, 0, 0, 0, 0, 0, 10, 10), 1e-9)
        assertFalse(OcrEngine.isSameRegionRect(0, 0, 0, 0, 0, 0, 10, 10))
    }

    @Test
    fun `overlapping eccentric boxes with high containment stay distinct`() {
        // (0,0,20,20) 与 (4,0,64,20) containment=0.80 且 IoU=0.25，但较大框中心 (34,10) 落在较小框外，不得误合并同名邻钮
        assertEquals(0.80, OcrEngine.containmentRatio(0, 0, 20, 20, 4, 0, 64, 20), 1e-9)
        assertEquals(0.25, OcrEngine.overlapRatio(0, 0, 20, 20, 4, 0, 64, 20), 1e-9)
        assertFalse(OcrEngine.isSameRegionRect(0, 0, 20, 20, 4, 0, 64, 20))
    }

    @Test
    fun `inverted and extreme coordinates never overflow or overlap`() {
        assertEquals(0.0, OcrEngine.overlapRatio(Int.MAX_VALUE, 0, Int.MIN_VALUE, 10, Int.MAX_VALUE, 0, Int.MIN_VALUE, 10), 1e-9)
        assertEquals(0.0, OcrEngine.containmentRatio(10, 0, 0, 10, 10, 0, 0, 10), 1e-9)
        assertFalse(OcrEngine.isSameRegionRect(Int.MAX_VALUE, 0, Int.MIN_VALUE, 10, Int.MAX_VALUE, 0, Int.MIN_VALUE, 10))
    }
}
