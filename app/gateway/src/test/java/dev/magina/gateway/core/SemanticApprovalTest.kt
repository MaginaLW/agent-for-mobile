package dev.magina.gateway.core

import java.util.concurrent.Callable
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

internal object IntentApprovalFixtures {
    const val CONTENT = "晚点到，先别等我"

    fun intent() = ApprovalIntent(
        intentId = "intent-1",
        riskTier = RiskTier.RETRACTABLE,
        actionKind = "发送消息",
        targetPackage = "com.tencent.mm",
        targetLabel = "文件传输助手",
        contentSha256 = InputCommitEvidence.sha256(CONTENT),
        contentLength = CONTENT.length,
        preview = CONTENT,
        createdAtMs = 1_000,
        ocrBaseline = IntentOcrBaseline.fromContent(CONTENT),
    )

    fun readback() = IntentEvidenceReadback(
        packageName = "com.tencent.mm",
        targetLabel = "文件传输助手",
        content = CONTENT,
        targetChannel = IntentReadbackChannel.A11Y,
        contentChannel = IntentReadbackChannel.A11Y,
    )
}

class SemanticApprovalTest {
    private val imeSessionId = "ime|0123456789abcdef01234567"
    private val nodeId = "7|com.tencent.mm:id/chat_input|android.widget.EditText|com.tencent.mm|10,20,100,80"
    private val strict = FocusIdentity(IdentitySource.A11Y, nodeId, imeSessionId)

    @Before fun setUp() = ConfirmApprovalArbiter.resetForTest()
    @After fun tearDown() = ConfirmApprovalArbiter.resetForTest()

    @Test
    fun `approval channel recorder and arbiter enforce single-winner CAS, nonce, replay, close, and concurrency`() {
        val f = CompletableFuture<Boolean>()
        val rec = ApprovalChannelRecorder(f::complete)
        assertNull(rec.winner())
        assertTrue(rec.decide(ApprovalChannel.OVERLAY, false))
        assertFalse(rec.decide(ApprovalChannel.NOTIFICATION, true))
        assertEquals(ApprovalChannel.OVERLAY, rec.winner())
        assertFalse(f.get())
        val rejectedRec = ApprovalChannelRecorder { false }
        assertFalse(rejectedRec.decide(ApprovalChannel.NOTIFICATION, true))
        assertNull(rejectedRec.winner())
        assertEquals("overlay" to "notification", ApprovalChannel.OVERLAY.wireName to ApprovalChannel.NOTIFICATION.wireName)

        val f1 = CompletableFuture<Boolean>()
        ConfirmApprovalArbiter.open("c-1", "n-1", f1::complete)
        assertEquals(ApprovalOutcome.NONCE_MISMATCH, ConfirmApprovalArbiter.decide("c-1", "n-2", true))
        assertEquals(ApprovalOutcome.ID_MISMATCH, ConfirmApprovalArbiter.decide("c-2", "n-1", true))
        assertEquals(ApprovalOutcome.ACCEPTED, ConfirmApprovalArbiter.decide("c-1", "n-1", true))
        assertEquals(ApprovalOutcome.ALREADY_DECIDED, ConfirmApprovalArbiter.decide("c-1", "n-1", false))
        assertTrue(f1.get())

        val f2 = CompletableFuture<Boolean>()
        ConfirmApprovalArbiter.open("c-2", "n-2", f2::complete)
        assertEquals(ApprovalOutcome.ID_MISMATCH, ConfirmApprovalArbiter.decide("c-1", "n-1", true))
        ConfirmApprovalArbiter.close("c-1") // 不误关 c-2
        f2.complete(false) // 悬浮卡先拒，通知不可翻盘
        assertEquals(ApprovalOutcome.ALREADY_DECIDED, ConfirmApprovalArbiter.decide("c-2", "n-2", true))
        ConfirmApprovalArbiter.close("c-2")
        assertEquals(ApprovalOutcome.NO_PENDING, ConfirmApprovalArbiter.decide("c-2", "n-2", true))

        val nonces = (1..200).map { ConfirmApprovalArbiter.newNonce() }
        assertEquals(200, nonces.toSet().size)
        assertTrue(nonces.all { it.matches(Regex("[0-9a-f]{32}")) })

        repeat(30) {
            ConfirmApprovalArbiter.resetForTest()
            val shared = CompletableFuture<Boolean>()
            ConfirmApprovalArbiter.open("c-1", "n-1", shared::complete)
            val outcomes = ConcurrentLinkedQueue<ApprovalOutcome>()
            val start = CompletableFuture<Unit>()
            val threads = listOf(true, false).map { allow ->
                Thread { start.get(); outcomes.add(ConfirmApprovalArbiter.decide("c-1", "n-1", allow)) }.also(Thread::start)
            }
            start.complete(Unit)
            threads.forEach(Thread::join)
            assertEquals(1, outcomes.count { it == ApprovalOutcome.ACCEPTED })
            assertTrue(shared.isDone)
        }
    }

    @Test
    fun `confirm notification content hides plaintext on lockscreen, carries 3 anchors when expanded, and only claims WeChat retract window`() {
        val secret = "转账 5000 元给张三"
        val pub = ConfirmNotificationContent.publicLine(RiskTier.RETRACTABLE, "发送消息", "文件传输助手")
        assertEquals("可撤回 · 发送消息 → 文件传输助手", pub)
        assertFalse(pub.contains(secret) || pub.contains("sha"))
        assertTrue(ConfirmNotificationContent.publicLine(RiskTier.IRREVERSIBLE, "click", "支付宝").startsWith("不可逆 · "))
        assertEquals("不可逆 · 危险动作 → 未知目标", ConfirmNotificationContent.publicLine(RiskTier.IRREVERSIBLE, "", ""))

        val expanded = ConfirmNotificationContent.expandedText(RiskTier.RETRACTABLE, "文件传输助手", secret)
        assertEquals(3, expanded.split("\n").size)
        assertTrue(expanded.contains("实际输入预览：$secret") && !expanded.contains("SHA-256") && !expanded.contains("前台"))
        assertTrue(ConfirmNotificationContent.expandedText(RiskTier.IRREVERSIBLE, "支付宝", null).contains("本次动作没有输入内容"))

        assertTrue(ConfirmNotificationContent.tierDetail(RiskTier.RETRACTABLE, "com.tencent.mm").contains("微信约 2 分钟"))
        val other = ConfirmNotificationContent.tierDetail(RiskTier.RETRACTABLE, "com.example.app")
        assertTrue(other.contains("以该 App 规则为准") && !other.contains("分钟"))
        val irrev = ConfirmNotificationContent.tierDetail(RiskTier.IRREVERSIBLE, "com.tencent.mm")
        assertTrue(irrev.contains("不可撤销") && !irrev.contains("撤回窗口"))
    }

    @Test
    fun `intent match policy enforces spec 2_3 rows, deliberately unchecked fields, tier narrowing, and overflow-safe clocks`() {
        val text = IntentApprovalFixtures.CONTENT
        fun input(body: String = text, exp: Long = 61_000) = InputCommitEvidence(7, body, body.length, InputCommitEvidence.sha256(body), strict, true, 1_000, exp)
        fun prep(label: String = "文件传输助手", pkg: String = "com.tencent.mm", exp: Long = 61_000) = PreparedTargetEvidence(3, label, pkg, strict, "[10,20][100,80]", 1_000, exp)
        fun ctx(pkg: String = "com.tencent.mm", act: String = ".ui.LauncherUI", boot: Boolean = false, inp: InputCommitEvidence? = input(), pr: PreparedTargetEvidence? = prep(), b: String? = "[10,20][100,80]") =
            SafetyContext(pkg, act, 42, true, boot, target = SafetyTarget(focusIdentity = strict, focusedInputBounds = b, inputCommitEvidence = inp, preparedTargetEvidence = pr))
        val intent = IntentApprovalFixtures.intent().copy(approvedAtMs = 2_000)

        // 基线 + 刻意不比的三行（activityName / identityBootstrapped / focusedInputBounds）
        assertEquals(IntentMatch.Matched, IntentMatchPolicy.matches(intent, ctx(), 10_000, true))
        assertEquals(IntentMatch.Matched, IntentMatchPolicy.matches(intent, ctx(act = ".ui.ChattingUI", boot = true, b = "[0,0][9,9]"), 10_000, true))
        assertEquals(IntentMatch.Matched, IntentMatchPolicy.matches(intent, ctx(act = "", b = null), 10_000, true))
        assertEquals(IntentMatch.Matched, IntentMatchPolicy.matches(intent, ctx(inp = input(exp = 5_001)), 5_000, true))
        assertEquals(IntentMatch.Matched, IntentMatchPolicy.matches(intent, ctx(pr = null), 10_000, requiresTargetSession = false))
        assertEquals(IntentMatch.Matched, IntentMatchPolicy.matches(intent, ctx(pr = prep(label = "张三")), 10_000, requiresTargetSession = false))

        // 各项负例
        for ((badCtx, now, reqSession, keyword) in listOf(
            listOf(ctx(pkg = "com.vivo.hiboard"), 10_000L, true, "前台包"),
            listOf(ctx(inp = input("已改动")), 10_000L, true, "内容"),
            listOf(ctx(inp = null), 10_000L, true, "输入提交证据"),
            listOf(ctx(inp = input(exp = 5_000)), 5_000L, true, "过期"),
            listOf(ctx(pr = prep(label = "张三")), 10_000L, true, "目标会话"),
            listOf(ctx(pr = prep(pkg = "com.xingin.xhs")), 10_000L, true, "包"),
            listOf(ctx(pr = prep(exp = 5_000)), 5_000L, true, "过期"),
            listOf(ctx(pr = null), 10_000L, true, "目标会话证据"),
            listOf(ctx(inp = input("已改动"), pr = null), 10_000L, false, "内容"),
        )) {
            val res = IntentMatchPolicy.matches(intent, badCtx as SafetyContext, now as Long, reqSession as Boolean)
            assertTrue("预期被拒含 $keyword，实际=$res", (res as? IntentMatch.Rejected)?.reason?.contains(keyword as String) == true)
        }

        // 三时钟分离 + 溢出安全
        assertFalse(IntentMatchPolicy.isIntentLive(intent.copy(approvedAtMs = null), 1_001, 360_000))
        assertTrue(IntentMatchPolicy.isIntentLive(intent, 11_500, 10_000)) // 从 approvedAt=2000 起算
        assertFalse(IntentMatchPolicy.isIntentLive(intent, 12_000, 10_000))
        assertFalse(IntentMatchPolicy.isIntentLive(intent, 1_999, 360_000))
        assertFalse(IntentMatchPolicy.isIntentLive(intent.copy(approvedAtMs = 999), 2_000, 360_000))
        for (badTtl in listOf(0L, -1L, Long.MIN_VALUE)) assertFalse(IntentMatchPolicy.isIntentLive(intent, 2_000, badTtl))
        assertFalse(IntentMatchPolicy.isIntentLive(intent.copy(createdAtMs = Long.MIN_VALUE, approvedAtMs = Long.MIN_VALUE), Long.MAX_VALUE, Long.MAX_VALUE))
        val nearMax = intent.copy(createdAtMs = Long.MAX_VALUE - 10, approvedAtMs = Long.MAX_VALUE - 5)
        assertTrue(IntentMatchPolicy.isIntentLive(nearMax, Long.MAX_VALUE, 6) && !IntentMatchPolicy.isIntentLive(nearMax, Long.MAX_VALUE, 5))
    }

    @Test
    fun `evidence rebuild policy enforces exact a11y, OCR +4 char tolerance, strict O vs 0 label, anti-forgery, and no plaintext leak`() {
        val intent = IntentApprovalFixtures.intent().copy(approvedAtMs = 1_000)
        val rb = IntentApprovalFixtures.readback()
        assertEquals(EvidenceRebuild.Rebuilt(intent.targetPackage, intent.targetLabel, intent.contentSha256, intent.contentLength), EvidenceRebuildPolicy.judge(intent, rb))
        assertTrue(EvidenceRebuildPolicy.judge(intent.copy(approvedAtMs = null), rb) is EvidenceRebuild.Unverified)
        assertTrue(EvidenceRebuildPolicy.judge(intent.copy(approvedAtMs = 999), rb) is EvidenceRebuild.Unverified)
        for (bad in listOf(rb.copy(packageName = null), rb.copy(targetLabel = ""), rb.copy(content = null))) {
            assertTrue(EvidenceRebuildPolicy.judge(intent, bad) is EvidenceRebuild.Unverified)
        }
        assertTrue(EvidenceRebuildPolicy.judge(intent, rb.copy(packageName = "other.pkg")) is EvidenceRebuild.Mismatch)
        assertTrue(EvidenceRebuildPolicy.judge(intent, rb.copy(targetLabel = "另一个会话")) is EvidenceRebuild.Unverified)
        for (badContent in listOf(IntentApprovalFixtures.CONTENT + "追加", IntentApprovalFixtures.CONTENT.dropLast(1), " " + IntentApprovalFixtures.CONTENT)) {
            assertTrue(EvidenceRebuildPolicy.judge(intent, rb.copy(content = badContent)) is EvidenceRebuild.Mismatch)
        }
        assertTrue(EvidenceRebuildPolicy.judge(intent.copy(contentLength = intent.contentLength + 1), rb) is EvidenceRebuild.Mismatch)
        assertTrue(EvidenceRebuildPolicy.judge(intent.copy(ocrBaseline = null), rb.copy(contentChannel = IntentReadbackChannel.OCR)) is EvidenceRebuild.Unverified)

        // OCR <= 4 额外字符容错；> 4 判 Mismatch；少字/替换判 Unverified；空白基线拒绝
        val code = "P0ALLOW-3479"
        val approved = intent.copy(contentSha256 = InputCommitEvidence.sha256(code), contentLength = code.length, ocrBaseline = IntentOcrBaseline.fromContent(code))
        for (extra in 0..4) {
            val obs = rb.copy(content = "  ｐＯａｌｌｏｗ - 3479 " + "字".repeat(extra), contentChannel = IntentReadbackChannel.OCR)
            assertTrue(EvidenceRebuildPolicy.judge(approved, obs) is EvidenceRebuild.Rebuilt)
        }
        val norm = checkNotNull(intent.contentNormalized)
        val ocrRb = rb.copy(contentChannel = IntentReadbackChannel.OCR)
        assertTrue(EvidenceRebuildPolicy.judge(intent, ocrRb.copy(content = norm + "新增五个字")) is EvidenceRebuild.Mismatch)
        assertTrue(EvidenceRebuildPolicy.judge(intent, ocrRb.copy(content = norm.dropLast(1))) is EvidenceRebuild.Unverified)
        assertTrue(EvidenceRebuildPolicy.judge(intent, ocrRb.copy(content = " \t\n　")) is EvidenceRebuild.Unverified)
        assertTrue(EvidenceRebuildPolicy.judge(intent.copy(contentSha256 = "invalid"), ocrRb) is EvidenceRebuild.Unverified)

        // 标题 OCR 仅明列字符归一，O != 0；伪造 baseline 被拒；toString 不泄私密文本
        val ocrTitle = EvidenceRebuildPolicy.judge(intent, rb.copy(targetLabel = "文 件·传输：助手", targetChannel = IntentReadbackChannel.OCR))
        assertEquals(intent.targetLabel, (ocrTitle as EvidenceRebuild.Rebuilt).targetLabel)
        assertTrue(EvidenceRebuildPolicy.judge(intent.copy(targetLabel = "AO"), rb.copy(targetLabel = "A0", targetChannel = IntentReadbackChannel.OCR)) is EvidenceRebuild.Unverified)
        val forged = intent.copy(ocrBaseline = IntentOcrBaseline.fromContent("替".repeat(intent.contentLength)))
        assertTrue(EvidenceRebuildPolicy.judge(forged, ocrRb.copy(content = "替".repeat(intent.contentLength))) is EvidenceRebuild.Unverified)
        val priv = intent.copy(preview = "private-preview-marker", ocrBaseline = IntentOcrBaseline.fromContent("private-norm-marker"))
        assertFalse(priv.toString().contains("private-preview-marker") || priv.toString().contains(priv.contentNormalized!!) || priv.toString().contains(priv.intentId))
        assertFalse(rb.copy(content = "private-input").toString().contains("private-input"))
    }

    @Test
    fun `intent approval store enforces one-shot consumption, timers, clock rollback or fault, and concurrency races`() {
        var now = 1_000L
        val intent = IntentApprovalFixtures.intent()
        fun newStore() = IntentApprovalStore(intent, "c-1", "n-1", clock = { now })

        // 未批准不能消费；拒绝终态不可复活；错误 id/nonce 不破坏当前轮
        for (tier in RiskTier.entries) {
            val s = IntentApprovalStore(intent.copy(riskTier = tier), "c-1", "n-1", clock = { now })
            assertNull(s.consume(intent.intentId))
            assertEquals(IntentApprovalOutcome.NO_PENDING, s.decide("c-1", "n-1", true))
        }
        val s1 = newStore()
        assertEquals(IntentApprovalOutcome.ID_MISMATCH, s1.decide("other", "n-1", true))
        assertEquals(IntentApprovalOutcome.NONCE_MISMATCH, s1.decide("c-1", "bad", true))
        now = 80_000
        assertEquals(IntentApprovalOutcome.APPROVED, s1.decide("c-1", "n-1", true))
        assertEquals(IntentApprovalOutcome.ALREADY_DECIDED, s1.decide("c-1", "n-1", false))
        assertEquals(80_000L, s1.consume(intent.intentId)?.approvedAtMs)
        assertNull(s1.consume(intent.intentId))

        // 拒绝与主动 discard 均不可复活；过期边界 91_000 与 TTL 80_000+360_000
        now = 1_000
        val denied = newStore()
        assertEquals(IntentApprovalOutcome.DENIED, denied.decide("c-1", "n-1", false))
        assertNull(denied.consume(intent.intentId))
        val exp = newStore()
        now = 91_000
        assertEquals(IntentApprovalOutcome.EXPIRED, exp.decide("c-1", "n-1", true))
        now = 1_000
        val ttlStore = newStore()
        now = 80_000
        ttlStore.decide("c-1", "n-1", true)
        now = 440_000
        assertNull(ttlStore.consume(intent.intentId))

        // 时钟倒退与异常直接销毁；已批准意图不能初始化新 store
        now = 1_000
        val rollback = newStore()
        now = 2_000; rollback.decide("c-1", "n-1", true)
        now = 3_000; assertFalse(rollback.expire())
        now = 2_500; assertNull(rollback.consume(intent.intentId))
        var boom = false
        val faulty = IntentApprovalStore(intent, "c-1", "n-1", clock = { if (boom) error("clock fail") else now })
        now = 1_000; faulty.decide("c-1", "n-1", true)
        boom = true; assertTrue(runCatching { faulty.expire() }.isFailure)
        boom = false; assertNull(faulty.consume(intent.intentId))
        assertTrue(runCatching { IntentApprovalStore(intent.copy(approvedAtMs = 1_000), "c", "n") }.exceptionOrNull() is IllegalArgumentException)

        // 并发竞争：允许/拒绝、并发 consume、截止点三方竞争
        fun <T> race(actions: List<() -> T>): List<T> {
            val exec = Executors.newFixedThreadPool(actions.size)
            val start = CountDownLatch(1)
            try {
                val futs = actions.map { a -> exec.submit(Callable { start.await(); a() }) }
                start.countDown()
                return futs.map { it.get(5, TimeUnit.SECONDS) }
            } finally {
                start.countDown()
                exec.shutdownNow()
                assertTrue(exec.awaitTermination(5, TimeUnit.SECONDS))
            }
        }
        now = 1_000
        repeat(15) {
            val s = newStore()
            val out = race(listOf({ s.decide("c-1", "n-1", true) }, { s.decide("c-1", "n-1", false) }))
            assertEquals(1, out.count { it == IntentApprovalOutcome.APPROVED || it == IntentApprovalOutcome.DENIED })
            assertEquals(IntentApprovalOutcome.APPROVED in out, s.consume(intent.intentId) != null)
        }
        val multi = newStore().apply { decide("c-1", "n-1", true) }
        assertEquals(1, race(List(8) { { multi.consume(intent.intentId) } }).count { it != null })
    }

    @Test
    fun `intent approval timing and dependencies pin defaults, overflow guards, tier match, and reader redaction`() {
        val t = IntentApprovalTiming()
        assertEquals(listOf(90_000L, 360_000L, 0L, 300_000L), listOf(t.decisionTimeoutMs, t.intentTtlMs, t.foregroundWaitBudgetMs(RiskTier.IRREVERSIBLE), t.foregroundWaitBudgetMs(RiskTier.RETRACTABLE)))
        assertEquals(120_000L to 120_000L, InputCommitEvidenceStore.DEFAULT_TTL_MS to PreparedTargetEvidenceStore.DEFAULT_TTL_MS)

        assertTrue(runCatching { IntentApprovalDependencies(RiskTier.RETRACTABLE) }.exceptionOrNull() is IllegalArgumentException)
        assertFalse(t.requiresEvidenceRebuild(RiskTier.IRREVERSIBLE))
        assertTrue(IntentApprovalDependencies(RiskTier.IRREVERSIBLE).rebuildEvidence(IntentApprovalFixtures.intent().copy(riskTier = RiskTier.IRREVERSIBLE, approvedAtMs = 1_000)) is EvidenceRebuild.Unverified)
        assertFalse(IntentApprovalTiming(retractableForegroundWaitBudgetMs = 29_999).requiresEvidenceRebuild(RiskTier.RETRACTABLE))
        assertTrue(IntentApprovalTiming(retractableForegroundWaitBudgetMs = 30_000).requiresEvidenceRebuild(RiskTier.RETRACTABLE))
        assertTrue(IntentApprovalTiming(decisionTimeoutMs = 120_000).requiresEvidenceRebuild(RiskTier.IRREVERSIBLE))
        assertTrue(IntentApprovalTiming(Long.MAX_VALUE, Long.MAX_VALUE, Long.MAX_VALUE).requiresEvidenceRebuild(RiskTier.IRREVERSIBLE))
        for (bad in listOf({ IntentApprovalTiming(decisionTimeoutMs = 0) }, { IntentApprovalTiming(intentTtlMs = 299_999) }, { IntentApprovalTiming(retractableForegroundWaitBudgetMs = -1) })) {
            assertTrue(runCatching(bad).exceptionOrNull() is IllegalArgumentException)
        }
        IntentApprovalTiming(intentTtlMs = 300_000)

        var reads = 0
        var obs = IntentApprovalFixtures.readback()
        val dep = IntentApprovalDependencies(RiskTier.RETRACTABLE, evidenceReader = IntentEvidenceReader { reads++; obs })
        val approved = IntentApprovalFixtures.intent().copy(approvedAtMs = 1_000)
        assertTrue(dep.rebuildEvidence(approved) is EvidenceRebuild.Rebuilt)
        obs = obs.copy(content = "改过的消息")
        assertTrue(dep.rebuildEvidence(approved) is EvidenceRebuild.Mismatch)
        assertEquals(2, reads)
        // 装配档位错配不调用 reader；reader 抛错返回 Unverified 且不漏敏感内容
        val wrongTier = IntentApprovalDependencies(RiskTier.IRREVERSIBLE, evidenceReader = IntentEvidenceReader { error("should not read") })
        assertTrue(wrongTier.rebuildEvidence(approved) is EvidenceRebuild.Unverified)
        val errRes = IntentApprovalDependencies(RiskTier.RETRACTABLE, evidenceReader = IntentEvidenceReader { error("private-readback") }).rebuildEvidence(approved)
        assertTrue(errRes is EvidenceRebuild.Unverified && !errRes.toString().contains("private-readback"))
    }
}
