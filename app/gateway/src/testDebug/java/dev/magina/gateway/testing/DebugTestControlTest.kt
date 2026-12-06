package dev.magina.gateway.testing

import dev.magina.gateway.core.ApprovalChannel
import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.core.Level
import dev.magina.gateway.core.SafetyContext
import dev.magina.gateway.core.SafetyGate
import dev.magina.gateway.core.SafetyPolicy
import dev.magina.gateway.core.SafetyTarget
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption

/** debug 测试控制文件、一次性 nonce、受控 stale 注入与原子文件落盘单测。 */
class DebugTestControlTest {
    @get:Rule val temp = TemporaryFolder()

    private val now = 1_000_000L
    private val targetPkg = "dev.magina.testtarget"
    private val wechatAttempt = TestConfirmationAttempt(
        "abc123def456", "press_key", "enter", "com.tencent.mm",
        inputLength = 19, inputSha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    )
    private val ownedAttempt = TestConfirmationAttempt("abc123def456", "ui_action", "click", targetPkg)

    private fun cap() = TestConfirmationCapture(byteArrayOf(1, 2, 3), cardVisible = true, attempts = 1)
    private fun expectErr(code: ErrorCode, block: () -> Unit): GatewayError =
        assertThrows(GatewayError::class.java, block).also { assertEquals(code, it.code) }

    private fun control(
        sleep: (Long) -> Unit = {},
        clock: () -> Long = { now },
        mono: () -> Long = clock,
        afterClaim: (File) -> Unit = {},
        deleter: (File) -> Boolean = { Files.deleteIfExists(it.toPath()) },
        writer: AtomicPrivateFileWriter = AtomicPrivateFileWriter(),
        timeoutMs: Long = 1_000,
    ) = DebugTestControl(temp.root, temp.root, clock, mono, sleep, afterControlClaimed = afterClaim, claimedDeleter = deleter, foregroundTimeoutMs = timeoutMs, atomicWriter = writer)

    private fun cmdJson(
        runId: String = "run-20260722-0001", leg: String = "stale", nonce: String = "nonce-default-0001",
        expiresAtMs: Long = now + 60_000, tool: String = "press_key", action: String = "enter",
        pkg: String = "com.tencent.mm", staleAfter: Boolean = (leg == "stale"), extra: String = "",
    ) = """{$extra"run_id":"$runId","leg":"$leg","nonce":"$nonce","expires_at_ms":$expiresAtMs,"tool":"$tool","action":"$action","initial_package":"$pkg","stale_after_allow":$staleAfter}"""

    private fun writeCmd(json: String) = File(temp.root, DebugTestControl.CONTROL_FILE_NAME).writeText(json)
    private fun stateText() = File(temp.root, DebugTestControl.STATE_FILE_NAME).readText()
    private fun claimedFiles() = temp.root.listFiles()?.filter { it.name.startsWith(".test-control.claimed-") }.orEmpty()

    @Test
    fun `allow, deny, timeout, decision channel, and NoopTestControl enforce contract`() {
        var caps = 0
        assertFalse(control().onConfirmationShown(wechatAttempt) { caps++; cap() }.armed)
        assertEquals(0, caps)

        // allow 腿：落盘摘要、不写预览、永不 home
        writeCmd(cmdJson(leg = "allow", nonce = "nonce-allow-0001"))
        val c1 = control(); var homes = 0
        val s1 = c1.onConfirmationShown(wechatAttempt, ::cap)
        c1.onConfirmationDecision(s1, TestConfirmationDecision.ALLOWED, ApprovalChannel.OVERLAY)
        c1.afterAllowed(s1, wechatAttempt, { homes++; true }) { TestForeground(true, "launcher") }
        assertTrue(s1.armed && homes == 0 && !File(temp.root, DebugTestControl.CONTROL_FILE_NAME).exists())
        val st1 = stateText()
        assertTrue(st1.contains("\"state\":\"allowed\"") && st1.contains("\"input_length\":19") && st1.contains(wechatAttempt.inputSha256!!))
        assertFalse(st1.contains("input_preview"))

        // notification 渠道写入 decided_via；timeout 不写 decided_via
        writeCmd(cmdJson(leg = "allow", nonce = "nonce-chan-0001"))
        val c2 = control(); val s2 = c2.onConfirmationShown(wechatAttempt, ::cap)
        c2.onConfirmationDecision(s2, TestConfirmationDecision.ALLOWED, ApprovalChannel.NOTIFICATION)
        assertTrue(stateText().contains("\"decided_via\":\"notification\""))

        writeCmd(cmdJson(leg = "allow", nonce = "nonce-chan-0002"))
        val c3 = control(); val s3 = c3.onConfirmationShown(wechatAttempt, ::cap)
        c3.onConfirmationDecision(s3, TestConfirmationDecision.TIMED_OUT, null)
        assertTrue(stateText().contains("\"state\":\"timed_out\"") && !stateText().contains("decided_via"))

        // deny 腿存证且 afterAllowed 拒
        writeCmd(cmdJson(leg = "deny", nonce = "nonce-deny-0001"))
        val c4 = control(); val s4 = c4.onConfirmationShown(wechatAttempt, ::cap)
        c4.onConfirmationDecision(s4, TestConfirmationDecision.DENIED, ApprovalChannel.OVERLAY)
        assertTrue(stateText().contains("\"state\":\"denied\"") && File(temp.root, "confirmation-${wechatAttempt.confirmationId}.png").isFile)
        expectErr(ErrorCode.E_BLOCKED) { c4.afterAllowed(s4, wechatAttempt, { homes++; true }) { TestForeground(true, "launcher") } }
        assertEquals(0, homes)

        // confirm_id 替换被拒；release NoopTestControl 全程惰性且无伪造决定接口
        writeCmd(cmdJson(leg = "allow", nonce = "nonce-swap-0001"))
        val c5 = control(); val s5 = c5.onConfirmationShown(wechatAttempt, ::cap)
        c5.onConfirmationDecision(s5, TestConfirmationDecision.ALLOWED, ApprovalChannel.OVERLAY)
        expectErr(ErrorCode.E_BLOCKED) { c5.afterAllowed(s5, wechatAttempt.copy(confirmationId = "000000000000"), { true }) { TestForeground(true, "launcher") } }

        val methods = TestControl::class.java.methods.map { it.name }
        assertFalse(methods.any { (it.contains("allow", true) || it.contains("deny", true)) && it.startsWith("set") })
        val noop = NoopTestControl(); var nCap = false; var nHome = false
        val ns = noop.onConfirmationShown(wechatAttempt) { nCap = true; cap() }
        noop.onConfirmationDecision(ns, TestConfirmationDecision.ALLOWED, ApprovalChannel.OVERLAY)
        noop.afterAllowed(ns, wechatAttempt, { nHome = true; true }) { TestForeground(true, "launcher") }
        assertFalse(ns.armed || nCap || nHome)
    }

    @Test
    fun `stale leg, single-decision guard, expiration, monotonic timeout, and evidence error fail closed`() {
        writeCmd(cmdJson(leg = "stale", nonce = "nonce-stale-0001"))
        var reads = 0; var homes = 0; val c = control()
        val s = c.onConfirmationShown(wechatAttempt, ::cap)
        c.onConfirmationDecision(s, TestConfirmationDecision.ALLOWED, ApprovalChannel.OVERLAY)
        c.afterAllowed(s, wechatAttempt, { homes++; true }) {
            when (++reads) { 1 -> TestForeground(false, ""); 2 -> TestForeground(true, "com.tencent.mm"); else -> TestForeground(true, "com.android.launcher") }
        }
        assertEquals(1, homes); assertEquals(3, reads)
        expectErr(ErrorCode.E_BLOCKED) { c.afterAllowed(s, wechatAttempt, { homes++; true }) { TestForeground(true, "launcher") } }
        assertEquals(1, homes)

        // 未允许 / DENIED / TIMED_OUT / 重复决定均不得 home
        listOf(null, TestConfirmationDecision.DENIED, TestConfirmationDecision.TIMED_OUT).forEachIndexed { idx, dec ->
            writeCmd(cmdJson(leg = "stale", nonce = "nonce-dec-000$idx"))
            val cd = control(); val sd = cd.onConfirmationShown(wechatAttempt, ::cap)
            dec?.let { cd.onConfirmationDecision(sd, it, ApprovalChannel.OVERLAY) }
            var h = 0
            expectErr(ErrorCode.E_BLOCKED) { cd.afterAllowed(sd, wechatAttempt, { h++; true }) { TestForeground(true, "launcher") } }
            assertEquals(0, h)
        }
        writeCmd(cmdJson(leg = "stale", nonce = "nonce-dup-0001"))
        val cr = control(); val sr = cr.onConfirmationShown(wechatAttempt, ::cap)
        cr.onConfirmationDecision(sr, TestConfirmationDecision.ALLOWED, ApprovalChannel.OVERLAY)
        expectErr(ErrorCode.E_BLOCKED) { cr.onConfirmationDecision(sr, TestConfirmationDecision.ALLOWED, ApprovalChannel.OVERLAY) }
        expectErr(ErrorCode.E_BLOCKED) { cr.afterAllowed(sr, wechatAttempt, { error("no home") }) { TestForeground(true, "launcher") } }

        // 确认期间过期、单调时钟超时、取证失败
        var curTime = now
        writeCmd(cmdJson(leg = "stale", nonce = "nonce-exp-0001", expiresAtMs = now + 10))
        val ce = control(clock = { curTime }); val se = ce.onConfirmationShown(wechatAttempt, ::cap)
        ce.onConfirmationDecision(se, TestConfirmationDecision.ALLOWED, ApprovalChannel.OVERLAY)
        curTime = now + 11
        expectErr(ErrorCode.E_BLOCKED) { ce.afterAllowed(se, wechatAttempt, { error("no home") }) { TestForeground(true, "launcher") } }

        var mono = 0L; var tHomes = 0
        writeCmd(cmdJson(leg = "stale", nonce = "nonce-to-0001"))
        val ct = control(mono = { mono }, sleep = { mono += it })
        val st = ct.onConfirmationShown(wechatAttempt, ::cap)
        ct.onConfirmationDecision(st, TestConfirmationDecision.ALLOWED, ApprovalChannel.OVERLAY)
        expectErr(ErrorCode.E_CHANNEL_DOWN) { ct.afterAllowed(st, wechatAttempt, { tHomes++; true }) { TestForeground(true, "com.tencent.mm") } }
        assertEquals(1, tHomes); assertTrue(mono >= 1_000)

        writeCmd(cmdJson(leg = "allow", nonce = "nonce-ev-0001"))
        expectErr(ErrorCode.E_CHANNEL_DOWN) { control().onConfirmationShown(wechatAttempt) { error("capture failed") } }
        assertTrue(stateText().contains("\"state\":\"error\""))
    }

    @Test
    fun `strict JSON validation, nonce ledger over 64 entries, crash-safe ordering, and atomic file cleanup`() {
        val valid = cmdJson(nonce = "nonce-types-0001")
        listOf(
            cmdJson(expiresAtMs = now - 1), cmdJson(runId = ""), cmdJson(leg = "purchase"), cmdJson(tool = "ui_action"),
            cmdJson(pkg = "com.example.other"), cmdJson(extra = "\"decision\":\"allowed\","),
            valid.replace("\"run_id\":\"run-20260722-0001\"", "\"run_id\":123"),
            valid.replace("\"expires_at_ms\":1060000", "\"expires_at_ms\":1060000.5"),
            valid.replace("\"stale_after_allow\":true", "\"stale_after_allow\":\"true\""),
            valid.replace("\"stale_after_allow\":true", "\"stale_after_allow\":false"),
            valid.replace("{", "{\"unknown\":true,"),
        ).forEach { json ->
            writeCmd(json); var caps = 0
            expectErr(ErrorCode.E_BLOCKED) { control().onConfirmationShown(wechatAttempt) { caps++; cap() } }
            assertEquals(0, caps); assertFalse(File(temp.root, DebugTestControl.CONTROL_FILE_NAME).exists())
        }

        // >64 次消费后首个 nonce 仍不可重放
        val cLedger = control()
        repeat(65) { i ->
            writeCmd(cmdJson(leg = "allow", nonce = "nonce-ledger-${i.toString().padStart(4, '0')}"))
            cLedger.onConfirmationShown(wechatAttempt, ::cap)
        }
        writeCmd(cmdJson(leg = "allow", nonce = "nonce-ledger-0000"))
        expectErr(ErrorCode.E_BLOCKED) { cLedger.onConfirmationShown(wechatAttempt, ::cap) }

        // claimed 隔离 + 先落盘 nonce 再删 claimed + 删除/写入失败行为
        var replaced = false
        val cIso = control(afterClaim = { if (!replaced) { replaced = true; writeCmd(cmdJson(leg = "allow", nonce = "nonce-claim-new-01")) } })
        writeCmd(cmdJson(leg = "allow", nonce = "nonce-claim-old-01"))
        cIso.onConfirmationShown(wechatAttempt, ::cap)
        assertTrue(File(temp.root, DebugTestControl.CONTROL_FILE_NAME).isFile)
        cIso.onConfirmationShown(wechatAttempt, ::cap)
        assertFalse(File(temp.root, DebugTestControl.CONTROL_FILE_NAME).exists())

        val events = mutableListOf<String>()
        val orderWriter = AtomicPrivateFileWriter(tempIdFactory = { "ord" }, mover = { s, d ->
            if (d.name == "test-control-consumed-nonces") events += "nonce"
            Files.move(s.toPath(), d.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
        })
        writeCmd(cmdJson(leg = "allow", nonce = "nonce-order-0001"))
        control(writer = orderWriter, deleter = { f -> events += "del"; Files.deleteIfExists(f.toPath()) }).onConfirmationShown(wechatAttempt, ::cap)
        assertTrue(events.indexOf("nonce") < events.indexOf("del"))

        writeCmd(cmdJson(leg = "allow", nonce = "nonce-delfail-0001"))
        expectErr(ErrorCode.E_BLOCKED) { control(deleter = { false }).onConfirmationShown(wechatAttempt, ::cap) }
        assertTrue(claimedFiles().isNotEmpty())
        writeCmd(cmdJson(leg = "allow", nonce = "nonce-delfail-0001"))
        expectErr(ErrorCode.E_BLOCKED) { control().onConfirmationShown(wechatAttempt, ::cap) }

        // AtomicPrivateFileWriter 写/移失败清理临时文件
        var tmp1: File? = null
        assertThrows(IllegalStateException::class.java) {
            AtomicPrivateFileWriter({ "wf" }, textWriter = { f, t -> tmp1 = f; f.writeText(t); error("boom") }).writeText(File(temp.root, "s.json"), "v")
        }
        assertFalse(tmp1!!.exists())
        var tmp2: File? = null
        assertThrows(IllegalStateException::class.java) {
            AtomicPrivateFileWriter({ "mf" }, bytesWriter = { f, b -> tmp2 = f; f.writeBytes(b) }, mover = { _, _ -> error("boom") }).writeBytes(File(temp.root, "e.png"), byteArrayOf(1))
        }
        assertFalse(tmp2!!.exists())
    }

    @Test
    fun `owned test-target stale tuple integrates with SafetyGate and blocks other tuples`() {
        val ownedCmd = cmdJson("owned-stale-run-01", "stale", "owned-stale-nonce-01", tool = "ui_action", action = "click", pkg = targetPkg, staleAfter = true)
        listOf(
            cmdJson(leg = "allow", nonce = "o-1", tool = "ui_action", action = "click", pkg = targetPkg, staleAfter = false),
            cmdJson(leg = "deny", nonce = "o-2", tool = "ui_action", action = "click", pkg = targetPkg, staleAfter = false),
            cmdJson(leg = "stale", nonce = "o-3", tool = "ui_action", action = "click", pkg = "com.tencent.mm", staleAfter = true),
            cmdJson(leg = "stale", nonce = "o-4", tool = "ui_action", action = "long_click", pkg = targetPkg, staleAfter = true),
            cmdJson(leg = "stale", nonce = "o-5", expiresAtMs = now + 300_001, tool = "ui_action", action = "click", pkg = targetPkg, staleAfter = true),
        ).forEach { bad ->
            writeCmd(bad); var caps = 0
            expectErr(ErrorCode.E_BLOCKED) { control().onConfirmationShown(ownedAttempt) { caps++; cap() } }
            assertEquals(0, caps)
        }

        // 完整 SafetyGate 联动：允许后切走前台 -> 原门在执行前拒 E_STALE_REF，handler/success/failure 均 0 次
        writeCmd(ownedCmd)
        val c = control()
        val initial = SafetyContext(targetPkg, ".MainActivity", 1, target = SafetyTarget("r1", "发送", "", "[1,2][3,4]", "a11y"))
        var ctx = initial; var homes = 0; var fgReads = 0; var ctxReads = 0; var handlers = 0; var okCb = 0; var failCb = 0
        var session: TestControlSession = InactiveTestControlSession
        val gate = SafetyGate(
            policy = SafetyPolicy(),
            confirmer = { d ->
                assertEquals("ui_action", d.toolName); assertEquals(targetPkg, d.initialPackage)
                session = c.onConfirmationShown(ownedAttempt, ::cap)
                c.onConfirmationDecision(session, TestConfirmationDecision.ALLOWED, ApprovalChannel.OVERLAY)
                true
            },
            contextProvider = { ctxReads++; ctx },
            onExecutionFailure = { failCb++ },
            afterConfirmationAllowed = { _, _, _ ->
                c.afterAllowed(session, ownedAttempt, { homes++; true }) {
                    when (++fgReads) {
                        1 -> TestForeground(false, "")
                        2 -> TestForeground(true, targetPkg)
                        else -> { ctx = initial.copy(packageName = "launcher", activityName = ".Home", revision = 2); TestForeground(true, "launcher") }
                    }
                }
            },
            afterExecutionSuccess = { _, _ -> okCb++ },
        )
        expectErr(ErrorCode.E_STALE_REF) {
            gate.execute("ui_action", Level.W, JSONObject().put("ref", "r1").put("action", "click")) { _, _ -> handlers++ }
        }
        assertEquals(1, homes); assertEquals(3, fgReads); assertEquals(2, ctxReads)
        assertEquals(0, handlers); assertEquals(0, okCb); assertEquals(0, failCb)
        val st = JSONObject(stateText())
        assertEquals("allowed", st.getString("state")); assertEquals("overlay", st.getString("decided_via"))
        assertEquals("owned-stale-nonce-01", st.getString("nonce")); assertEquals(targetPkg, st.getString("initial_package"))

        // 留在目标前台报 E_CHANNEL_DOWN 而非假 stale
        var mono = 0L
        writeCmd(cmdJson("owned-stale-run-02", "stale", "owned-stale-nonce-02", tool = "ui_action", action = "click", pkg = targetPkg, staleAfter = true))
        val ct = control(mono = { mono }, sleep = { mono += it }, timeoutMs = 100)
        val st2 = ct.onConfirmationShown(ownedAttempt, ::cap)
        ct.onConfirmationDecision(st2, TestConfirmationDecision.ALLOWED, ApprovalChannel.OVERLAY)
        expectErr(ErrorCode.E_CHANNEL_DOWN) { ct.afterAllowed(st2, ownedAttempt, { true }) { TestForeground(true, targetPkg) } }
        assertEquals(100L, mono)
    }
}
