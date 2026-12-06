package dev.magina.gateway.a11y

import dev.magina.gateway.core.SafetyPolicy
import dev.magina.gateway.core.TextNorm
import dev.magina.gateway.ocr.OcrEngine
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** OCR 融合、单通道+惰性 2x 局部读回与动作前二次校验（含 exact_nav 五道护栏）单测。 */
class OcrPoliciesTest {
    private val norm: (String) -> String = { it.replace(" ", "").lowercase() }

    private fun host(
        ref: String = "e1", box: IntRect = IntRect(0, 0, 100, 40),
        label: String = "", desc: String = "", source: String = "a11y",
    ) = FusionHost(ref, box, label, desc, source)

    @Test
    fun `OcrFusionPolicy decides Fuse, DropDuplicate, and Standalone accurately`() {
        val line = IntRect(10, 10, 90, 30)
        assertEquals(FusionDecision.Standalone, OcrFusionPolicy.decide(line, "会话标题", emptyList(), norm))
        assertEquals(FusionDecision.Standalone, OcrFusionPolicy.decide(IntRect(200, 200, 280, 220), "文件传输助手", listOf(host(box = IntRect(0, 0, 50, 20))), norm))
        assertEquals(FusionDecision.Fuse("e7"), OcrFusionPolicy.decide(IntRect(10, 10, 190, 50), "文件传输助手", listOf(host("e7", IntRect(0, 0, 200, 60))), norm))
        assertEquals(FusionDecision.Fuse("small"), OcrFusionPolicy.decide(IntRect(10, 10, 190, 50), "标题", listOf(host("big", IntRect(0, 0, 1000, 400)), host("small", IntRect(0, 0, 200, 60))), norm))
        assertEquals(FusionDecision.Standalone, OcrFusionPolicy.decide(IntRect(0, 0, 10, 10), "字", listOf(host("huge", IntRect(0, 0, 400, 400))), norm))
        assertEquals(FusionDecision.Fuse("edge"), OcrFusionPolicy.decide(IntRect(0, 0, 10, 10), "字", listOf(host("edge", IntRect(0, 0, 40, 30))), norm))
        assertEquals(FusionDecision.Standalone, OcrFusionPolicy.decide(line, "这一行", listOf(host("e3", label = "上一行", source = "fused")), norm))
        assertEquals(FusionDecision.Standalone, OcrFusionPolicy.decide(line, "文字", listOf(host("o1", source = "ocr")), norm))
        assertEquals(FusionDecision.DropDuplicate, OcrFusionPolicy.decide(line, "文件传输助手", listOf(host(label = "文件传输助手")), norm))
        assertEquals(FusionDecision.DropDuplicate, OcrFusionPolicy.decide(line, "file  transfer", listOf(host(label = "File Transfer")), norm))
        assertEquals(FusionDecision.Standalone, OcrFusionPolicy.decide(line, "选择聊天", listOf(host(label = "正在充电 85%")), norm))
        assertEquals(FusionDecision.Standalone, OcrFusionPolicy.decide(line, "搜索聊天记录", listOf(host(label = "搜")), norm))
        assertEquals(FusionDecision.DropDuplicate, OcrFusionPolicy.decide(line, "文件传输助手", listOf(host(label = "文件传输")), norm))
        assertEquals(FusionDecision.DropDuplicate, OcrFusionPolicy.decide(line, "返回", listOf(host(desc = "返回")), norm))

        val b = IntRect(0, 0, 10, 10)
        assertTrue(b.contains(0, 0) && b.contains(9, 9) && !b.contains(10, 5) && !b.contains(5, 10))
        assertEquals(100L, b.area); assertEquals(5, b.centerX)
    }

    @Test
    fun `OcrReadbackPolicy short-circuits lazily, avoids concatenation, and clusters rows accurately`() {
        val ranFail = mutableListOf<ReadbackPassKind>()
        val failRes = resolveExpectedReadback("输入样例ADB微信校验文本", allow2x = false) { pass ->
            ranFail += pass
            when (pass) {
                ReadbackPassKind.BASE_1X -> listOf(ReadbackLine("|输入样例ADB微信交验文本", 0.72f, 20, 20, 620, 64))
                ReadbackPassKind.ENHANCED_1X -> listOf(ReadbackLine("输入样例ADB微信校验视则", 0.80f, 18, 19, 622, 65))
                else -> emptyList()
            }
        }
        assertFalse(failRes.verified); assertNull(failRes.matchedPass)
        assertEquals(listOf(ReadbackPassKind.BASE_1X, ReadbackPassKind.ENHANCED_1X), ranFail)
        assertEquals("输入样例ADB微信校验视则", failRes.text); assertEquals(ReadbackPassKind.ENHANCED_1X, failRes.diagnosticPass)

        val ran2x = mutableListOf<ReadbackPassKind>()
        val ok2x = resolveExpectedReadback("输入样例ADB微信校验文本", allow2x = true) { pass ->
            ran2x += pass
            when (pass) {
                ReadbackPassKind.BASE_1X -> listOf(ReadbackLine("|输入样例ADB微信交验文本", 0.72f, 20, 20, 620, 64))
                ReadbackPassKind.BASE_2X -> listOf(ReadbackLine("输入样例ADB微信校验文本", 0.76f, 19, 19, 621, 65))
                else -> error("unexpected $pass")
            }
        }
        assertTrue(ok2x.verified); assertEquals(ReadbackPassKind.BASE_2X, ok2x.matchedPass)
        assertEquals(listOf(ReadbackPassKind.BASE_1X, ReadbackPassKind.BASE_2X), ran2x)

        val ran1x = mutableListOf<ReadbackPassKind>()
        val ok1x = resolveExpectedReadback("输入样例ADB微信校验文本", allow2x = true) { pass ->
            ran1x += pass
            if (pass == ReadbackPassKind.BASE_1X) listOf(ReadbackLine("输入样例ADB微信校验文本", 0.85f, 20, 20, 620, 64)) else error("unexpected")
        }
        assertTrue(ok1x.verified); assertEquals(listOf(ReadbackPassKind.BASE_1X), ran1x)

        assertFalse(resolveExpectedReadback("   　\t", false) { listOf(ReadbackLine("任意文本", 0.90f, 10, 10, 100, 50)) }.verified)

        assertEquals("第一段 第二段 第二段", formatReadbackLines(listOf(
            ReadbackLine("第二段", 0.88f, 220, 18, 400, 58),
            ReadbackLine("第一段", 0.90f, 10, 22, 180, 62),
            ReadbackLine("第二段", 0.85f, 10, 90, 190, 130),
        )))
        assertEquals("样例字 ADB", formatReadbackLines(listOf(
            ReadbackLine("ADB", 0.90f, 120, 26, 200, 54), ReadbackLine("样例字", 0.90f, 10, 20, 115, 62),
        )))
        assertEquals("上行左 高框右 下行中", formatReadbackLines(listOf(
            ReadbackLine("高框右", 0.85f, 300, 0, 420, 40),
            ReadbackLine("上行左", 0.90f, 10, 0, 120, 12),
            ReadbackLine("下行中", 0.90f, 140, 24, 240, 36),
        )))

        val fast = resolveStandaloneReadback(true) { pass ->
            if (pass == ReadbackPassKind.BASE_2X) listOf(ReadbackLine("清晰草稿", 0.82f, 10, 10, 200, 50)) else error("unexpected")
        }
        assertEquals("清晰草稿", fast.text); assertEquals(ReadbackPassKind.BASE_2X, fast.diagnosticPass)

        val fb = resolveStandaloneReadback(true) { pass ->
            when (pass) {
                ReadbackPassKind.BASE_2X -> emptyList()
                ReadbackPassKind.BASE_1X -> listOf(ReadbackLine("噪声", Float.NaN, 10, 10, 80, 40))
                ReadbackPassKind.ENHANCED_1X -> listOf(ReadbackLine("清晰结果", 0.78f, 10, 10, 180, 45))
                else -> emptyList()
            }
        }
        assertEquals("清晰结果", fb.text); assertEquals(ReadbackPassKind.ENHANCED_1X, fb.diagnosticPass)

        assertTrue(shouldUpsampleReadbackCrop(1475, 112) && shouldUpsampleReadbackCrop(32, 32))
        assertFalse(shouldUpsampleReadbackCrop(20, 20) || shouldUpsampleReadbackCrop(2500, 112) || shouldUpsampleReadbackCrop(1475, 400))
    }

    @Test
    fun `OcrRefReverifyPolicy handles 2x mapping, height gate, and exact_nav guardrails including traditional folding`() {
        assertEquals(0.65f, MIN_ACTION_OCR_CONFIDENCE, 0f)
        assertEquals(0.50f, OcrEngine.MIN_CONF, 0f)
        assertEquals(60, SMALL_TEXT_UPSAMPLE_MAX_HEIGHT_PX)
        assertTrue(shouldTrySmallTextUpsample2x(43) && shouldTrySmallTextUpsample2x(59))
        assertFalse(shouldTrySmallTextUpsample2x(60) || shouldTrySmallTextUpsample2x(0) || shouldTrySmallTextUpsample2x(-4))

        assertEquals(IntRect(169, 88, 451, 132), mapUpsampled2xBoxToPiece(IntRect(338, 176, 902, 264), 620, 220))
        assertEquals(IntRect(169, 88, 452, 133), mapUpsampled2xBoxToPiece(IntRect(339, 177, 903, 265), 620, 220))
        assertEquals(IntRect(0, 0, 620, 220), mapUpsampled2xBoxToPiece(IntRect(-10, -5, 1300, 500), 620, 220))
        assertEquals(IntRect(200, 100, 200, 100), mapUpsampled2xBoxToPiece(IntRect(400, 200, 300, 100), 620, 220))

        // 1x 漏识 + <60px -> 触发 2x 命中；>=60px 或 1x 已命中 -> 跳过 2x
        var calls2x = 0
        val hit2x = resolveOcrWithSmallTextUpsample(
            TextNorm.ocr("文件传输助手"), 310, 110, 43, 620, 220,
            recognize1x = { listOf(OcrCandidateLine("PA2553橫屏确认卡验收-202", 0.82f, IntRect(169, 157, 620, 190))) },
            recognize2x = { calls2x++; listOf(OcrCandidateLine("文件传输助手", 0.78f, IntRect(338, 176, 902, 262))) },
        )
        assertEquals(1, calls2x); assertTrue(hit2x.usedUpsample2x); assertEquals(IntRect(169, 88, 451, 131), hit2x.hit?.box)

        var skipped2x = 0
        val hit1x = resolveOcrWithSmallTextUpsample(
            TextNorm.ocr("发送"), 310, 110, 38, 620, 220,
            recognize1x = { listOf(OcrCandidateLine("发送", 0.71f, IntRect(270, 91, 350, 129))) },
            recognize2x = { skipped2x++; emptyList() },
        )
        assertEquals(0, skipped2x); assertFalse(hit1x.usedUpsample2x); assertNotNull(hit1x.hit)

        val tallMiss = resolveOcrWithSmallTextUpsample(
            TextNorm.ocr("文件传输助手"), 310, 110, 60, 620, 220,
            recognize1x = { emptyList() }, recognize2x = { skipped2x++; emptyList() },
        )
        assertEquals(0, skipped2x); assertNull(tallMiss.hit)

        // exact_nav 兜底：PA2553 左窗 44px「文件传输助手」通过，含繁简折叠
        val policy = SafetyPolicy(sensitiveTargets = listOf("银行卡号"))
        val expected = IntRect(216, 282, 498, 326)
        val localExact = IntRect(169, 88, 451, 132)
        val cfg = ExactNavFallbackConfig("文件传输助手", expected, 47, 194, OcrEngine.MIN_CONF, policy::containsProtectedActionKeyword)

        val navHit = resolveOcrWithSmallTextUpsample(
            TextNorm.ocr("文件传输助手"), expected.centerX - 47, expected.centerY - 194, 44, 620, 220,
            recognize1x = { listOf(OcrCandidateLine("PA2553橫屏确认卡验收-202", 0.82f, IntRect(169, 156, 620, 189))) },
            recognize2x = { listOf(OcrCandidateLine("PA2553橫屏确认卡验收-202", 0.85f, IntRect(338, 312, 1240, 378))) },
            exactNavConfig = cfg,
            recognize1xExactNav = { listOf(OcrCandidateLine("文件传输助手", 0.54f, localExact), OcrCandidateLine("PA2553橫屏确认卡验收-202", 0.82f, IntRect(169, 156, 620, 189))) },
        )
        assertTrue(navHit.usedExactNavFallback && !navHit.usedUpsample2x && navHit.hit?.text == "文件传输助手")

        // 繁简双向折合通过
        assertEquals("文件传輸助手", selectExactNavMatch(listOf(OcrCandidateLine("文件传輸助手", 0.51f, localExact)), "文件传输助手", expected, 47, 194, hasProtectedKeyword = policy::containsProtectedActionKeyword)?.text)
        assertEquals("文件传输助手", selectExactNavMatch(listOf(OcrCandidateLine("文件传输助手", 0.54f, localExact)), "文件传輸助手", expected, 47, 194, hasProtectedKeyword = policy::containsProtectedActionKeyword)?.text)

        // exact_nav 五道护栏 fail-closed 矩阵
        fun rejectNav(label: String, lines: List<OcrCandidateLine>) =
            assertNull("should reject $label", selectExactNavMatch(lines, label, expected, 47, 194, hasProtectedKeyword = policy::containsProtectedActionKeyword))

        listOf("发送", "删除", "支付", "确认", "123", "文件助", "").forEach { s ->
            assertFalse(isExactNavLabelEligible(s)); rejectNav(s, listOf(OcrCandidateLine(s, 0.58f, localExact)))
        }
        listOf("确认发送", "立即支付", "删除聊天", "转账给张三", "我的银行卡号", "確認發送", "立即購買", "刪除聊天", "轉賬給張三", "提交訂單").forEach { p ->
            assertTrue(policy.containsProtectedActionKeyword(p)); rejectNav(p, listOf(OcrCandidateLine(p, 0.60f, localExact)))
        }
        listOf("文件传输助", "文件传输助于", "文件传输入助手").forEach { f -> rejectNav("文件传输助手", listOf(OcrCandidateLine(f, 0.62f, localExact))) }
        rejectNav("文件传输助手", listOf(OcrCandidateLine("文件传输助手", 0.49f, localExact))) // low conf
        rejectNav("文件传输助手", listOf(OcrCandidateLine("文件传输助手", 0.55f, IntRect(169, 95, 451, 125)))) // low IoU
        rejectNav("文件传输助手", listOf(OcrCandidateLine("文件传输助手", 0.55f, IntRect(169, 104, 451, 148)))) // high drift
        rejectNav("文件传输助手", listOf(OcrCandidateLine("文件传输助手", 0.54f, localExact), OcrCandidateLine("文件传输助手", 0.56f, IntRect(169, 150, 451, 194)))) // duplicate
        listOf("删除", "发 送", "确认", "發送", "刪除", "確認", "發 送").forEach { ov ->
            rejectNav("文件传输助手", listOf(OcrCandidateLine("文件传输助手", 0.54f, localExact), OcrCandidateLine(ov, 0.70f, IntRect(200, 134, 320, 170))))
        }
    }
}
