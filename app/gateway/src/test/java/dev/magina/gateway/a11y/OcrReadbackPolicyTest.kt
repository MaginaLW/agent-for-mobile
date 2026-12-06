package dev.magina.gateway.a11y

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class OcrReadbackPolicyTest {

    @Test
    fun `never concatenates mismatched base_1x and enhanced_1x failures`() {
        val ran = mutableListOf<ReadbackPassKind>()
        val resolution = resolveExpectedReadback(
            expected = "输入样例ADB微信校验文本",
            allow2x = false,
        ) { pass ->
            ran.add(pass)
            when (pass) {
                ReadbackPassKind.BASE_1X -> listOf(
                    ReadbackLine("|输入样例ADB微信交验文本", 0.72f, 20, 20, 620, 64),
                )
                ReadbackPassKind.ENHANCED_1X -> listOf(
                    ReadbackLine("输入样例ADB微信校验视则", 0.80f, 18, 19, 622, 65),
                )
                else -> emptyList()
            }
        }

        assertFalse(resolution.verified)
        assertNull(resolution.matchedPass)
        assertEquals(listOf(ReadbackPassKind.BASE_1X, ReadbackPassKind.ENHANCED_1X), ran)
        assertEquals("输入样例ADB微信校验视则", resolution.text)
        assertFalse(resolution.text!!.contains("交验"))
        assertEquals(ReadbackPassKind.ENHANCED_1X, resolution.diagnosticPass)
    }

    @Test
    fun `lazy short-circuits on base_2x without running enhanced passes`() {
        val ran = mutableListOf<ReadbackPassKind>()
        val resolution = resolveExpectedReadback(
            expected = "输入样例ADB微信校验文本",
            allow2x = true,
        ) { pass ->
            ran.add(pass)
            when (pass) {
                ReadbackPassKind.BASE_1X -> listOf(
                    ReadbackLine("|输入样例ADB微信交验文本", 0.72f, 20, 20, 620, 64),
                )
                ReadbackPassKind.BASE_2X -> listOf(
                    ReadbackLine("输入样例ADB微信校验文本", 0.76f, 19, 19, 621, 65),
                )
                else -> error("unexpected pass $pass")
            }
        }

        assertTrue(resolution.verified)
        assertEquals(ReadbackPassKind.BASE_2X, resolution.matchedPass)
        assertEquals("输入样例ADB微信校验文本", resolution.text)
        assertEquals(listOf(ReadbackPassKind.BASE_1X, ReadbackPassKind.BASE_2X), ran)
    }

    @Test
    fun `short-circuits immediately on base_1x without allocating 2x`() {
        val ran = mutableListOf<ReadbackPassKind>()
        val resolution = resolveExpectedReadback(
            expected = "输入样例ADB微信校验文本",
            allow2x = true,
        ) { pass ->
            ran.add(pass)
            when (pass) {
                ReadbackPassKind.BASE_1X -> listOf(
                    ReadbackLine("输入样例ADB微信校验文本", 0.85f, 20, 20, 620, 64),
                )
                else -> error("unexpected pass $pass")
            }
        }

        assertTrue(resolution.verified)
        assertEquals(ReadbackPassKind.BASE_1X, resolution.matchedPass)
        assertEquals(listOf(ReadbackPassKind.BASE_1X), ran)
    }

    @Test
    fun `blank normalized expectation never verifies as true`() {
        val resolution = resolveExpectedReadback(
            expected = "   　\t",
            allow2x = false,
        ) { pass ->
            when (pass) {
                ReadbackPassKind.BASE_1X -> listOf(ReadbackLine("任意文本", 0.90f, 10, 10, 100, 50))
                else -> emptyList()
            }
        }

        assertFalse(resolution.verified)
        assertNull(resolution.matchedPass)
        assertEquals("任意文本", resolution.text)
    }

    @Test
    fun `clusters same-row y jitter left-to-right and preserves duplicate text on distinct rows`() {
        val formatted = formatReadbackLines(
            listOf(
                // 同一首行右段 top=18 略高于左段 top=22，必须先聚类成同行再按 left 排序
                ReadbackLine("第二段", 0.88f, 220, 18, 400, 58),
                ReadbackLine("第一段", 0.90f, 10, 22, 180, 62),
                // 第二行存在相同字样的真实重复行，绝不能按同文误去重
                ReadbackLine("第二段", 0.85f, 10, 90, 190, 130),
            ),
        )

        assertEquals("第一段 第二段 第二段", formatted)
    }

    @Test
    fun `standalone readback prefers confident base_2x and falls back cleanly without concatenation`() {
        val fastRan = mutableListOf<ReadbackPassKind>()
        val fast = resolveStandaloneReadback(allow2x = true) { pass ->
            fastRan.add(pass)
            when (pass) {
                ReadbackPassKind.BASE_2X -> listOf(ReadbackLine("清晰草稿", 0.82f, 10, 10, 200, 50))
                else -> error("unexpected fallback $pass")
            }
        }
        assertEquals("清晰草稿", fast.text)
        assertEquals(ReadbackPassKind.BASE_2X, fast.diagnosticPass)
        assertEquals(listOf(ReadbackPassKind.BASE_2X), fastRan)

        val fallback = resolveStandaloneReadback(allow2x = true) { pass ->
            when (pass) {
                ReadbackPassKind.BASE_2X -> listOf(ReadbackLine("弱识别", 0.50f, 10, 10, 200, 50))
                ReadbackPassKind.BASE_1X -> listOf(ReadbackLine("弱原图", 0.45f, 10, 10, 200, 50))
                ReadbackPassKind.ENHANCED_1X -> listOf(ReadbackLine("清晰增强图", 0.88f, 10, 10, 200, 50))
                else -> emptyList()
            }
        }
        assertEquals("清晰增强图", fallback.text)
        assertEquals(ReadbackPassKind.ENHANCED_1X, fallback.diagnosticPass)
    }

    @Test
    fun `shouldUpsampleReadbackCrop guards small input crops and rejects large regions`() {
        assertTrue(shouldUpsampleReadbackCrop(1475, 112))
        assertTrue(shouldUpsampleReadbackCrop(32, 32))
        assertFalse(shouldUpsampleReadbackCrop(20, 20))
        assertFalse(shouldUpsampleReadbackCrop(2500, 112))
        assertFalse(shouldUpsampleReadbackCrop(1475, 400))
    }

    @Test
    fun `tall anchor does not merge two separate short vertical rows while matching CJK and ASCII on same row`() {
        val mixed = formatReadbackLines(
            listOf(
                ReadbackLine("ADB", 0.90f, 120, 26, 200, 54),
                ReadbackLine("样例字", 0.90f, 10, 20, 115, 62),
            ),
        )
        assertEquals("样例字 ADB", mixed)

        val separateRows = formatReadbackLines(
            listOf(
                // 首个框高度 40 (0..40)，不应把 0..12 与 24..36 聚到同一行后再按 left 乱序拼接
                ReadbackLine("高框右", 0.85f, 300, 0, 420, 40),
                ReadbackLine("上行左", 0.90f, 10, 0, 120, 12),
                ReadbackLine("下行中", 0.90f, 140, 24, 240, 36),
            ),
        )
        assertEquals("上行左 高框右 下行中", separateRows)
    }

    @Test
    fun `blank base_2x and NaN confidence fall back cleanly in standalone readback`() {
        val out = resolveStandaloneReadback(allow2x = true) { pass ->
            when (pass) {
                ReadbackPassKind.BASE_2X -> emptyList()
                ReadbackPassKind.BASE_1X -> listOf(ReadbackLine("噪声", Float.NaN, 10, 10, 80, 40))
                ReadbackPassKind.ENHANCED_1X -> listOf(ReadbackLine("清晰结果", 0.78f, 10, 10, 180, 45))
                else -> emptyList()
            }
        }
        assertEquals("清晰结果", out.text)
        assertEquals(ReadbackPassKind.ENHANCED_1X, out.diagnosticPass)
    }
}
