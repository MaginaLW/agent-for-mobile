package dev.magina.gateway.core

import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AuditTest {

    private fun withTempDir(block: (File) -> Unit) {
        val dir = File(System.getProperty("java.io.tmpdir"), "audit-test-${System.nanoTime()}")
        try {
            dir.mkdirs()
            block(dir)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `audit redacts type_text plaintext without mutating caller args and copies other tools`() {
        val secret = "仅用于审计脱敏回归的秘密文本-7f83"
        val orig = JSONObject().put("text", secret).put("mode", "replace").put("ref", "e7")
        val sanitized = sanitizeAuditArgs("type_text", orig)
        val line = buildAuditLine("2026-07-22T10:00:00.000", "a-000001", "type_text", sanitized, "OK", "a11y", 12, "").toString()

        assertFalse(line.contains(secret))
        assertFalse(sanitized.has("text"))
        assertEquals(secret.length, sanitized.getInt("text_length"))
        assertEquals(InputCommitEvidence.sha256(secret), sanitized.getString("text_sha256"))
        assertEquals("replace", sanitized.getString("mode"))
        assertEquals(secret, orig.getString("text"))

        val other = JSONObject().put("key", "home")
        val otherCopy = sanitizeAuditArgs("press_key", other)
        other.put("key", "enter")
        assertEquals("home", otherCopy.getString("key"))
    }

    @Test
    fun `audit counts write failures without throwing and prunes only expired files`() {
        val failing = Audit({ throw java.io.IOException("模拟目录不可用") })
        repeat(2) { failing.write("a-1", "press_key", JSONObject().put("key", "enter"), "OK", "safety", 1) }
        assertEquals(2L, failing.writeFailures)

        withTempDir { dir ->
            val old = File(dir, "20200101.jsonl").apply {
                writeText("{}\n")
                setLastModified(System.currentTimeMillis() - (Audit.RETENTION_DAYS + 5) * 24 * 3600 * 1000)
            }
            val fresh = File(dir, "20991231.jsonl").apply { writeText("{}\n") }
            val audit = Audit({ dir })
            audit.write("a-1", "press_key", JSONObject().put("key", "enter"), "OK", "safety", 1)
            assertEquals(0L, audit.writeFailures)
            assertFalse(old.exists())
            assertTrue(fresh.exists())

            // 目录不可用时计写盘失败
            dir.deleteRecursively()
            dir.writeText("not-a-dir")
            val broken = Audit({ dir })
            broken.write("a-2", "press_key", JSONObject(), "OK", "safety", 1)
            assertTrue(broken.writeFailures > 0)
        }
    }

    @Test
    fun `audit reader handles missing dir, listDays sorting, filters, malformed lines, redaction, stats, and 1MiB tail`() {
        val missing = File(System.getProperty("java.io.tmpdir"), "audit-missing-${System.nanoTime()}")
        val missingPage = AuditLogReader.readDay(missing)
        assertNull(missingPage.dayKey)
        assertTrue(missingPage.availableDays.isEmpty() && missingPage.records.isEmpty())

        withTempDir { dir ->
            File(dir, "notes.txt").writeText("ignored\n")
            assertNull(AuditLogReader.readDay(dir).dayKey)

            for (name in listOf("20261124.jsonl", "20261126.jsonl", "20261125.jsonl", "backup-20261126.jsonl", "20261126.txt")) {
                File(dir, name).writeText("{}\n")
            }
            File(dir, "20261127.jsonl").mkdirs()
            assertEquals(listOf("20261126", "20261125", "20261124"), AuditLogReader.listDays(dir))

            val secret = "高度机密测试内容-9182"
            File(dir, "20261126.jsonl").writeText(
                listOf(
                    buildAuditLine("2026-11-26T10:00:01.000", "a-1", "device_info", JSONObject(), "OK", "api", 15, "").toString(),
                    "{broken-json-line",
                    buildAuditLine("2026-11-26T10:00:02.000", "a-2", "ui_find", JSONObject().put("text", "我的淘宝"), "E_NOT_FOUND", "a11y", 210, "origin=macro").toString(),
                    buildAuditLine("2026-11-26T10:00:03.000", "a-3", "type_text", JSONObject().put("text", secret).put("mode", "replace"), "OK", "a11y", 340, "").toString(),
                    buildAuditLine("2026-11-26T10:00:04.000", "a-4", "press_key", JSONObject().put("key", "enter"), "E_BLOCKED", "overlay", 5200, "risk=confirmation_required;confirmation=denied").toString(),
                ).joinToString("\n") + "\n",
            )

            val all = AuditLogReader.readDay(dir, filter = AuditFilter.ALL)
            assertEquals("20261126", all.dayKey)
            val s = all.summary!!
            assertEquals(listOf(4, 2, 2, 1, 1, 1, 0), listOf(s.totalCount, s.okCount, s.failureCount, s.safetyCount, s.macroCount, s.malformedLines, s.macroExecCount))
            assertEquals("E_BLOCKED", s.topFailureCode)
            assertEquals(listOf("a-4", "a-3", "a-2", "a-1"), all.records.map { it.id })
            val typeRec = all.records.first { it.id == "a-3" }
            assertFalse(typeRec.argsSummary.contains(secret))
            assertTrue(typeRec.argsSummary.contains("text=<redacted:${secret.length}>"))
            assertEquals(listOf("a-4", "a-2"), AuditLogReader.readDay(dir, filter = AuditFilter.FAILURES).records.map { it.id })
            assertEquals(listOf("a-4"), AuditLogReader.readDay(dir, filter = AuditFilter.SAFETY).records.map { it.id })
            assertEquals(listOf("a-2"), AuditLogReader.readDay(dir, filter = AuditFilter.MACRO).records.map { it.id })
            assertEquals(listOf("a-4", "a-3"), AuditLogReader.readDay(dir, limit = 2).records.map { it.id })

            // macroExecCount 与 topFailureCode 字典序决胜
            File(dir, "20261205.jsonl").writeText(
                listOf(
                    buildAuditLine("2026-12-05T08:00:01.000", "a-1", "skill_macro_exec", JSONObject(), "OK", "macro", 120, "").toString(),
                    buildAuditLine("2026-12-05T08:00:02.000", "a-2", "ui_find", JSONObject(), "E_TIMEOUT", "a11y", 500, "origin=macro").toString(),
                    buildAuditLine("2026-12-05T08:00:03.000", "a-3", "skill_macro_exec", JSONObject(), "E_TIMEOUT", "macro", 620, "").toString(),
                    buildAuditLine("2026-12-05T08:00:04.000", "a-4", "ui_action", JSONObject(), "E_BLOCKED", "safety", 10, "").toString(),
                    buildAuditLine("2026-12-05T08:00:05.000", "a-5", "ui_action", JSONObject(), "E_BLOCKED", "safety", 10, "").toString(),
                ).joinToString("\n") + "\n",
            )
            val s2 = AuditLogReader.readDay(dir).summary!!
            assertEquals(2, s2.macroExecCount)
            assertEquals("E_BLOCKED", s2.topFailureCode)
            File(dir, "20261204.jsonl").writeText(buildAuditLine("2026-12-04T08:00:01.000", "a-6", "skill_macro_exec", JSONObject(), "OK", "macro", 90, "").toString() + "\n")
            assertNull(AuditLogReader.readDay(dir, requestedDay = "20261204").summary!!.topFailureCode)

            // 超过 MAX_READ_BYTES(1MiB) 尾部切片读取
            val pad = "x".repeat(400)
            val big = File(dir, "20261206.jsonl")
            big.writeText((1..2800).joinToString("\n") { i ->
                buildAuditLine("2026-12-06T10:00:00.000", "a-%06d".format(i), "ui_snapshot", JSONObject().put("pad", pad), "OK", "a11y", 10, "").toString()
            } + "\n")
            assertTrue(big.length() > AuditLogReader.MAX_READ_BYTES)
            val tail = AuditLogReader.readDay(dir, requestedDay = "20261206", limit = 5)
            assertEquals("a-002800", tail.records.first().id)
            assertEquals(5, tail.records.size)
            assertEquals(0, tail.summary!!.malformedLines)
        }
    }
}
