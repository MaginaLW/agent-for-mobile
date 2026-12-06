package dev.magina.gateway.core

import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class TextNormTest {

    @Test
    fun `ocr and label normalization preserve boundaries and LabelMatchPolicy requires exact match`() {
        assertEquals("p0all0w-123!", TextNorm.ocr("　ＰＯＡＬＬＯＷ - １２３！\t\n"))
        assertEquals("中文🙂,句号。", TextNorm.ocr(" 中文🙂，句号。 "))
        assertNotEquals(TextNorm.label("AO"), TextNorm.label("A0"))
        assertEquals("文件传输助手", TextNorm.label("文 件·传输：助手•"))

        assertEquals(LabelMatchPolicy.Verdict.MATCH, LabelMatchPolicy.verdict("张三", " 张 三 "))
        assertEquals(LabelMatchPolicy.Verdict.PARTIAL, LabelMatchPolicy.verdict("张三", "张"))
        assertEquals(LabelMatchPolicy.Verdict.PARTIAL, LabelMatchPolicy.verdict("张三", " "))
        assertEquals(LabelMatchPolicy.Verdict.PARTIAL, LabelMatchPolicy.verdict("", ""))
        assertEquals(LabelMatchPolicy.Verdict.DIFFERENT, LabelMatchPolicy.verdict("张三", "张三、李四群"))
        assertEquals(LabelMatchPolicy.Verdict.DIFFERENT, LabelMatchPolicy.verdict("张三", "张三备份"))

        // OCR 1:1 繁→简，但 label() 与 LabelMatchPolicy 严格不折叠
        assertEquals("文件传输助手", TextNorm.ocr("文件传輸助手"))
        assertEquals("pa2553横屏确认卡验收-20261122", TextNorm.ocr("PA2553橫屏确认卡验收-20261122"))
        assertEquals("文件传輸助手", TextNorm.label("文件传輸助手"))
        assertEquals(LabelMatchPolicy.Verdict.DIFFERENT, LabelMatchPolicy.verdict("文件传输助手", "文件传輸助手"))
    }

    @Test
    fun `traditional table invariants, fast path, PA2553 OCR samples, and safety keyword invariance hold`() {
        val trad = TraditionalToSimplified.TRAD
        val simp = TraditionalToSimplified.SIMP
        assertEquals(2334, trad.size)
        assertEquals(trad.size, simp.size)
        for (i in trad.indices) {
            if (i > 0) assertTrue("TRAD 须严格升序 index=$i", trad[i - 1] < trad[i])
            assertTrue("不得自映射 index=$i", trad[i] != simp[i])
            assertEquals("映射须幂等 index=$i", simp[i], TraditionalToSimplified.foldChar(simp[i]))
            val once = TraditionalToSimplified.fold(trad[i].toString())
            assertEquals(simp[i].toString(), once)
            assertEquals(once, TraditionalToSimplified.fold(once))
        }

        for (s in listOf("", "PA2553-2026", "文件传输助手", "著作", "著", "发送", "删除", "确认")) {
            assertSame("应走零分配快路径：$s", s, TextNorm.foldTraditionalToSimplified(s))
        }
        assertFalse(trad.contains('\u8457'))

        for ((t, s) in listOf('輸' to '输', '橫' to '横', '發' to '发', '刪' to '删', '確' to '确', '認' to '认', '傳' to '传', '轉' to '转', '帳' to '帐', '賬' to '账', '購' to '购', '買' to '买', '註' to '注', '銷' to '销', '載' to '载', '碼' to '码', '權' to '权', '許' to '许', '結' to '结', '訂' to '订', '單' to '单', '裝' to '装', '廠' to '厂', '臺' to '台', '裡' to '里', '復' to '复', '評' to '评', '論' to '论')) {
            assertEquals(s, TraditionalToSimplified.foldChar(t))
        }
        assertEquals(TextNorm.ocr("文件传输助手"), TextNorm.ocr("文件传輸助手"))
        assertEquals(TextNorm.ocr("PA2553横屏确认卡验收-20261122"), TextNorm.ocr("PA2553橫屏确认卡验收-20261122"))

        var cursor: File? = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        val safetyFile = generateSequence(cursor) { it.parentFile }
            .flatMap { sequenceOf(File(it, "gateway/src/main/assets/skillpack/safety.json"), File(it, "app/gateway/src/main/assets/skillpack/safety.json")) }
            .first(File::isFile)
        val safety = JSONObject(safetyFile.readText())
        val words = buildList {
            for (k in listOf("danger_words", "action_confirm_words", "send_words", "sensitive_targets")) {
                val arr = safety.getJSONArray(k)
                for (i in 0 until arr.length()) add(arr.getString(i))
            }
            addAll(SafetyPolicy.DEFAULT_IRREVERSIBLE_WORDS)
            addAll(SafetyPolicy.DEFAULT_RETRACTABLE_WORDS)
            addAll(SafetyPolicy.DEFAULT_ACTION_CONFIRM_WORDS)
            addAll(listOf("密码", "收款", "风险", "警告"))
        }.distinct()
        assertTrue(words.isNotEmpty())
        for (w in words) assertEquals("安全词「$w」在繁→简下必须不变", w, TextNorm.foldTraditionalToSimplified(w))
    }
}
