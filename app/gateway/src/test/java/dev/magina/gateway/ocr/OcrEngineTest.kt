package dev.magina.gateway.ocr

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class OcrEngineTest {
    @Test
    fun `overlapRatio and containmentRatio handle identical, disjoint, partial, nested, and extreme rects`() {
        assertEquals(1.0, OcrEngine.overlapRatio(0, 0, 100, 50, 0, 0, 100, 50), 1e-9)
        assertEquals(0.0, OcrEngine.overlapRatio(0, 0, 10, 10, 20, 20, 30, 30), 1e-9)
        assertEquals(0.0, OcrEngine.overlapRatio(0, 0, 10, 10, 10, 0, 20, 10), 1e-9)
        assertEquals(25.0 / 175.0, OcrEngine.overlapRatio(0, 0, 10, 10, 5, 5, 15, 15), 1e-9)
        assertEquals(25.0 / 400.0, OcrEngine.overlapRatio(0, 0, 20, 20, 5, 5, 10, 10), 1e-9)
        assertEquals(0.0, OcrEngine.overlapRatio(0, 0, 0, 0, 0, 0, 10, 10), 1e-9)
        assertEquals(0.0, OcrEngine.overlapRatio(Int.MAX_VALUE, 0, Int.MIN_VALUE, 10, Int.MAX_VALUE, 0, Int.MIN_VALUE, 10), 1e-9)
        assertEquals(0.0, OcrEngine.containmentRatio(10, 0, 0, 10, 10, 0, 0, 10), 1e-9)
        assertEquals(0.0, OcrEngine.containmentRatio(0, 0, 0, 0, 0, 0, 10, 10), 1e-9)
    }

    @Test
    fun `isSameRegionRect merges PA2553 nested send button and high IoU while rejecting giant, adjacent, low-overlap, and eccentric boxes`() {
        // PA2553 微信右窗绿底「发送」钮双跑嵌套框
        assertTrue(OcrEngine.overlapRatio(2674, 1877, 2750, 1914, 2651, 1876, 2789, 1918) < 0.50)
        assertEquals(1.0, OcrEngine.containmentRatio(2674, 1877, 2750, 1914, 2651, 1876, 2789, 1918), 1e-9)
        assertTrue(OcrEngine.isSameRegionRect(2674, 1877, 2750, 1914, 2651, 1876, 2789, 1918))
        assertTrue(OcrEngine.isSameRegionRect(0, 0, 100, 40, 5, 0, 105, 40))

        // 巨大外框、相邻不重叠、低重叠、偏心大框、零面积、反序极值一律不合并
        assertFalse(OcrEngine.isSameRegionRect(0, 0, 20, 20, 5, 5, 10, 10))
        assertFalse(OcrEngine.isSameRegionRect(2650, 1876, 2730, 1918, 2732, 1876, 2812, 1918))
        assertFalse(OcrEngine.isSameRegionRect(0, 0, 10, 10, 5, 5, 15, 15))
        assertEquals(0.80, OcrEngine.containmentRatio(0, 0, 20, 20, 4, 0, 64, 20), 1e-9)
        assertFalse(OcrEngine.isSameRegionRect(0, 0, 20, 20, 4, 0, 64, 20))
        assertFalse(OcrEngine.isSameRegionRect(0, 0, 0, 0, 0, 0, 10, 10))
        assertFalse(OcrEngine.isSameRegionRect(Int.MAX_VALUE, 0, Int.MIN_VALUE, 10, Int.MAX_VALUE, 0, Int.MIN_VALUE, 10))
    }
}
