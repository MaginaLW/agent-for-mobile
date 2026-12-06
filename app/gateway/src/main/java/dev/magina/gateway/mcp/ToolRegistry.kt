package dev.magina.gateway.mcp

import android.graphics.Bitmap
import android.graphics.Rect
import android.os.Process
import android.os.SystemClock
import dev.magina.gateway.BuildConfig
import dev.magina.gateway.Gateway
import dev.magina.gateway.a11y.ConversationTitleElement
import dev.magina.gateway.a11y.ConversationTitlePolicy
import dev.magina.gateway.a11y.GatewayA11yService
import dev.magina.gateway.a11y.isExactNavLabelEligible
import dev.magina.gateway.core.*
import dev.magina.gateway.overlay.ConfirmCardTarget
import dev.magina.gateway.overlay.ConfirmNotificationRequest
import dev.magina.gateway.overlay.ConfirmOverlay
import dev.magina.gateway.overlay.confirmCardVisibleInCapture
import dev.magina.gateway.testing.*
import dev.magina.gateway.tools.IntentSendObservation
import dev.magina.gateway.tools.IntentTools
import dev.magina.gateway.tools.UiTools
import dev.magina.gateway.tools.createIntentSendObservation
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.UUID

internal enum class CallOrigin(val wireName: String) { MODEL("model"), MACRO("macro") }

internal fun parseConversationTitleElements(snapshotJson: JSONObject, paneFilter: String? = null): List<ConversationTitleElement> {
    val els = snapshotJson.optJSONArray("elements") ?: return emptyList()
    return buildList(els.length()) {
        for (i in 0 until els.length()) {
            val o = els.optJSONObject(i) ?: continue
            val pane = o.optString("pane")
            if (!paneFilter.isNullOrBlank() && pane.isNotBlank() && pane != paneFilter && pane != "full") continue
            val b = o.optJSONArray("bounds")?.takeIf { it.length() == 4 } ?: continue
            val conf = if (o.has("confidence")) o.optDouble("confidence").takeIf(Double::isFinite) else null
            add(ConversationTitleElement(o.optString("text"), o.optString("desc"), o.optString("source"), conf, b.optInt(0), b.optInt(1), b.optInt(2), b.optInt(3)))
        }
    }
}

/** Android 只读目标与内容重建通道：严格只读，绝不写输入框或导航。 */
internal class AndroidIntentEvidenceReader(
    private val a11yProvider: () -> GatewayA11yService?,
    private val targetPaneProvider: () -> String?,
    private val settleWaitMs: Long = 300L,
    private val sleep: (Long) -> Unit = { Thread.sleep(it) },
) : IntentEvidenceReader {
    override fun read(): IntentEvidenceReadback {
        val a11y = a11yProvider() ?: return unavailable()
        val first = readOnce(a11y) ?: return unavailable()
        return (if ((!first.second || !first.third) && settleWaitMs > 0L) { sleep(settleWaitMs); readOnce(a11y) } else first)?.first ?: unavailable()
    }

    private fun readOnce(a11y: GatewayA11yService): Triple<IntentEvidenceReadback, Boolean, Boolean>? {
        val ctx = runCatching { a11y.ctx(Gateway.caps()) }.getOrNull() ?: return null
        val pkg = ctx.optString("app").takeIf { ctx.optBoolean("foreground_known", false) && it.isNotBlank() } ?: return null
        val pane = targetPaneProvider()
        val title = runCatching { a11y.forceFreshVision("interactive") }.getOrNull()?.let { snap ->
            val r = a11y.paneRegionBounds(pane)
            ConversationTitlePolicy.readTitle(parseConversationTitleElements(snap, pane), r.left, r.top, r.width(), r.height(), snap.optBoolean("blocking_overlay", false))
        }
        val f = runCatching { UiTools.focusedInputSnapshot(a11y) }.getOrNull()
        val (content, ch) = f?.readableText?.let { it to IntentReadbackChannel.A11Y }
            ?: (runCatching { a11y.ocrReadInputBarRegion(f?.bounds).text }.getOrNull() to IntentReadbackChannel.OCR)
        return Triple(IntentEvidenceReadback(pkg, title?.label, content, title?.channel ?: IntentReadbackChannel.A11Y, ch), title != null, f?.identity != null)
    }

    private fun unavailable() = IntentEvidenceReadback(null, null, null, IntentReadbackChannel.A11Y, IntentReadbackChannel.A11Y)
}

/** MCP 工具注册与统一安全门执行管线（MODEL 与 MACRO 共用同一黑名单、SafetyGate、ConfirmOverlay 与 Audit）。 */
object ToolRegistry {
    internal const val OCR_REVERIFY_EXACT_NAV_NOTE = "ocr_reverify=exact_nav"
    internal val BLOCKED_APP_ALLOWED: Set<String> = ToolCatalog.BLOCKED_APP_ALLOWED
    val tools: List<ToolSpec> = ToolCatalog.baseTools + MacroToolCatalog.tools

    private val byName = tools.associateBy { it.name }
    private val intentObsInstance by lazy { UUID.randomUUID().toString() }

    internal class CallScope(val toolName: String, val argsFingerprint: String) {
        var safetyNote = ""; var intentObservation: IntentSendObservation? = null; var contextReads = 0
        var testSession: TestControlSession = InactiveTestControlSession; var testAttempt: TestConfirmationAttempt? = null
        var targetLabel = ""; var targetWindowPane: String? = null; var inputPreview: String? = null
        var debugStaleInjected = false; var semanticIntentActive = false
        var initialUiLabelText: String? = null; var initialUiLabelDesc: String? = null
        private var captured = false

        fun readContext(reader: () -> SafetyContext): SafetyContext {
            if (++contextReads > 1) safetyNote += ";context=rechecked"
            return reader().also { ctx ->
                if (contextReads == 1 && !captured) {
                    captured = true
                    targetLabel = ctx.target?.preparedTargetEvidence?.label.orEmpty()
                    targetWindowPane = ctx.target?.windowPane
                    inputPreview = ctx.target?.inputCommitEvidence?.preview
                    initialUiLabelText = ctx.target?.text; initialUiLabelDesc = ctx.target?.description
                    semanticIntentActive = ctx.target?.preparedTargetEvidence != null && ctx.target.inputCommitEvidence != null
                }
            }
        }

        fun appendSafetyNote(token: String) {
            if (token.isNotBlank() && safetyNote.split(';').none { it == token }) {
                safetyNote = if (safetyNote.isEmpty()) token else "$safetyNote;$token"
            }
        }
    }

    fun listToolsJson(): JSONArray = ToolCatalog.listToolsJson(tools)
    internal fun channelOf(name: String): String = ToolCatalog.channelOf(name)
    internal fun originAuditToken(origin: CallOrigin): String = "origin=${origin.wireName}"
    fun call(name: String, args: JSONObject): ToolResult = dispatch(name, args, CallOrigin.MODEL)
    internal fun callFromMacro(name: String, args: JSONObject): ToolResult = dispatch(name, args, CallOrigin.MACRO)

    private fun dispatch(name: String, args: JSONObject, origin: CallOrigin): ToolResult =
        if (shouldSerializeUiCall(byName[name]?.level, name, args.optBoolean("scroll_search", false))) {
            Gateway.uiMutationCoordinator.runExclusive { callInternal(name, args, origin) }
        } else callInternal(name, args, origin)

    internal fun isExactNavFallbackEligible(
        policy: SafetyPolicy, action: String, isOcrOnly: Boolean, label: String, desc: String,
        bounds: String, source: String, windowPane: String?, baseContext: SafetyContext, args: JSONObject,
    ): Boolean = action == "click" && isOcrOnly && isExactNavLabelEligible(label) &&
        policy.assess("ui_action", Level.W, args, baseContext.copy(target = SafetyTarget(args.optString("ref"), label, desc, bounds, source, windowPane = windowPane))) == SafetyDecision.Allowed

    internal fun requireExactNavStillAllowed(policy: SafetyPolicy, args: JSONObject, resolvedContext: SafetyContext) {
        if (policy.assess("ui_action", Level.W, args, resolvedContext) != SafetyDecision.Allowed) {
            throw GatewayError(ErrorCode.E_BLOCKED, "OCR 精确导航兜底复核目标未通过免确认普通点击复验，已 fail-closed 拒绝", "safety")
        }
    }

    private fun callInternal(name: String, args: JSONObject, origin: CallOrigin): ToolResult {
        val spec = byName[name]
        val policy = SafetyPolicy(Gateway.skills.dangerWords, Gateway.skills.sendWords, Gateway.skills.sensitiveTargets, Gateway.skills.actionConfirmWords)
        val actArg = args.optString("action").ifEmpty { null }; val keyArg = args.optString("key").ifEmpty { null }
        val scroll = args.optBoolean("scroll_search", false)
        val isSend = name == "ui_action" && actArg in setOf("click", "long_click") &&
            GatewayA11yService.instance?.peekCachedRef(args.optString("ref"))?.let {
                policy.isRetractableSendLabel(listOf(it.label, it.desc).filter(String::isNotBlank).joinToString(" "))
            } == true
        invalidateInputEvidenceForMutation(Gateway.inputCommitEvidence, spec?.level, name, keyArg, actArg, scroll, isSend)
        invalidatePreparedTargetForMutation(Gateway.preparedTargetEvidence, spec?.level, name, keyArg, scroll, actArg, isSend)

        val auditId = Gateway.audit.nextId(); val start = SystemClock.elapsedRealtime()
        val call = CallScope(name, SafetyPolicy.fingerprint(args)).apply {
            if (origin != CallOrigin.MODEL) appendSafetyNote(originAuditToken(origin))
            intentObservation = createIntentSendObservation(BuildConfig.DEBUG, name, auditId, Process::myPid, { intentObsInstance }, SystemClock::elapsedRealtime)
        }
        val auditArgs = sanitizeAuditArgs(name, args)

        fun finish(env: JSONObject, code: String, ch: String, img: String? = null): ToolResult {
            Gateway.audit.write(auditId, name, auditArgs, code, ch, SystemClock.elapsedRealtime() - start, call.safetyNote + call.intentObservation?.auditNote().orEmpty())
            return ToolResult(env, img)
        }
        if (spec == null) {
            val e = GatewayError(ErrorCode.E_INVALID_ARG, "未知工具：$name")
            return finish(Envelope.err(e, ctxSnapshot(), auditId), e.code.name, "")
        }

        return try {
            if (name == "type_text") guardPreparedTargetTypeTextArgs(args, Gateway.preparedTargetEvidence, Gateway.inputCommitEvidence)
            val fg = GatewayA11yService.instance?.foregroundPackage()
            if (Gateway.skills.isBlockedApp(fg) && !ToolCatalog.blockedAppAllows(name, args)) {
                throw GatewayError(ErrorCode.E_BLOCKED, "前台是敏感 app（$fg），默认拒绝一切读写", fallback = "press_key(home) 离开后继续任务，并在报告中说明")
            }
            val data = newSafetyGate(call, policy).execute(name, spec.level, args) { frozenArgs, validatedCtx ->
                Gateway.retryGuard.checkAllowed(name, call.argsFingerprint)
                executeValidated(spec, frozenArgs, validatedCtx, call, policy).also {
                    runCatching { Gateway.retryGuard.recordSuccess(name, call.argsFingerprint) }
                        .onFailure { err -> call.appendSafetyNote("retry_success_record=error:${err.javaClass.simpleName}") }
                }
            }
            val img = if (name == "screen_capture") data.optString("base64").ifEmpty { null }.also { data.remove("base64") } else null
            finish(Envelope.ok(data, ctxSnapshot(), auditId), "OK", ToolCatalog.channelOf(name), img)
        } catch (e: GatewayError) {
            if (name == "type_text") Gateway.preparedTargetEvidence.clear()
            finish(Envelope.err(e, runCatching { ctxSnapshot() }.getOrElse { JSONObject() }, auditId), e.code.name, e.channel)
        } catch (e: Exception) {
            if (name == "type_text") Gateway.preparedTargetEvidence.clear()
            val ge = GatewayError(ErrorCode.E_INTERNAL, "${e.javaClass.simpleName}: ${e.message}")
            finish(Envelope.err(ge, runCatching { ctxSnapshot() }.getOrElse { JSONObject() }, auditId), "E_INTERNAL", "")
        }
    }

    private fun runOverlayConfirmation(
        decision: SafetyDecision.ConfirmationRequired, call: CallScope,
        cid: String, nonce: String, timeoutMs: Long = ConfirmOverlay.DEFAULT_CONFIRM_TIMEOUT_MS,
    ): Pair<Boolean, ApprovalChannel?> {
        call.appendSafetyNote("risk=confirmation_required;args_fp=${decision.argsFingerprint};confirmation=requested")
        val attempt = TestConfirmationAttempt(cid, decision.toolName, decision.action, decision.initialPackage, decision.inputLength, decision.inputSha256)
        call.testAttempt = attempt
        var via: ApprovalChannel? = null
        val phrase = when {
            decision.toolName == "press_key" && decision.action.equals("enter", ignoreCase = true) -> "发送消息"
            decision.toolName == "press_key" -> "按键 ${decision.action}"
            decision.action.isNotBlank() -> "${decision.action} 危险目标"
            else -> decision.toolName
        }
        return try {
            val ok = ConfirmOverlay.ask(
                Gateway.appContext, decision.cardText(cid), GatewayA11yService.instance, timeoutMs,
                onShownBeforeButtonsEnabled = { t -> call.testSession = Gateway.testControl.onConfirmationShown(attempt) { captureConfirmCard(t) } },
                onDecisionObserved = { obs, ch -> via = ch; Gateway.testControl.onConfirmationDecision(call.testSession, obs, ch) },
                notification = ConfirmNotificationRequest(
                    cid, nonce, decision.riskTier, phrase,
                    call.targetLabel.ifBlank { "${decision.initialPackage}（未绑定会话标题）" }, decision.initialPackage, call.inputPreview,
                ),
            )
            call.appendSafetyNote("confirmation=${if (ok) "allowed" else "denied"}")
            via?.let { call.appendSafetyNote("decided_via=${it.wireName}") }
            ok to via
        } catch (e: Throwable) {
            call.appendSafetyNote("confirmation=error:${(e as? GatewayError)?.code ?: e.javaClass.simpleName}")
            throw e
        }
    }

    private fun newSafetyGate(call: CallScope, policy: SafetyPolicy): SafetyGate {
        val timing = IntentApprovalTiming()
        val semantic = SemanticIntentConfig(
            timing = timing,
            dependenciesForTier = { tier ->
                if (tier == RiskTier.RETRACTABLE) IntentApprovalDependencies(tier, timing, AndroidIntentEvidenceReader({ GatewayA11yService.instance }, { call.targetWindowPane }))
                else IntentApprovalDependencies(tier, timing)
            },
            clock = Gateway.monotonicClock,
            confirmationIdGenerator = ConfirmationIdGenerator::next,
            intentConfirmer = { dec, _, cid, nonce ->
                val (ok, ch) = runOverlayConfirmation(dec, call, cid, nonce, timing.decisionTimeoutMs)
                IntentConfirmationResult(ok, ch, cid, nonce)
            },
            currentForegroundPackage = {
                GatewayA11yService.instance?.let { s ->
                    runCatching { s.foregroundDiagnostics() }.getOrNull()
                        ?.takeIf { it.optBoolean("foreground_known", false) }?.optString("package")?.takeIf(String::isNotBlank)
                }
            },
            installRebuiltEvidence = ::installRebuiltEvidence,
            onAuditNote = call::appendSafetyNote,
            disableForegroundWait = { call.debugStaleInjected },
        )
        return SafetyGate(
            policy = policy,
            confirmer = { runOverlayConfirmation(it, call, ConfirmationIdGenerator.next(), ConfirmApprovalArbiter.newNonce()).first },
            contextProvider = { frozenArgs -> call.readContext { safetyContext(call.toolName, frozenArgs, call, policy) } },
            onExecutionFailure = { err -> if (err !is GatewayError || err.code != ErrorCode.E_RETRY_EXHAUSTED) Gateway.retryGuard.recordFailure(call.toolName, call.argsFingerprint) },
            afterConfirmationAllowed = { _, _, _ ->
                val attempt = call.testAttempt ?: throw GatewayError(ErrorCode.E_INTERNAL, "确认完成但缺少同一次确认编号", "safety")
                val a11y = GatewayA11yService.require()
                Gateway.testControl.afterAllowed(
                    call.testSession, attempt, { a11y.globalKey("home") },
                    { a11y.ctx(Gateway.caps()).let { TestForeground(it.optBoolean("foreground_known", false), it.optString("app")) } },
                )
                if (call.testSession.armed && runCatching { a11y.ctx(Gateway.caps()).optString("app") }.getOrNull()?.let { it != attempt.initialPackage } == true) {
                    call.debugStaleInjected = true
                }
            },
            afterExecutionSuccess = { tool, ctx ->
                if ((tool == "press_key" || tool == "ui_action") && ctx.target?.preparedTargetEvidence != null) Gateway.preparedTargetEvidence.clear()
                if (tool == "ui_action" && ctx.target?.inputCommitEvidence != null) Gateway.inputCommitEvidence.clear()
            },
            semanticIntent = semantic,
        )
    }

    private fun installRebuiltEvidence(approved: ApprovalIntent, rebuilt: EvidenceRebuild.Rebuilt): Boolean {
        val a11y = GatewayA11yService.instance ?: return false
        val f = UiTools.focusedInputSnapshot(a11y); val id = f.identity ?: return false; val b = f.bounds?.let(::boundsStr)
        if (!FocusIdentity.boundsConsistent(id.source, b)) return false
        val topo = runCatching { a11y.ctx(Gateway.caps()).optString("window_topology") }.getOrNull()
        if (topo == "same_app_multi" && (id.source == IdentitySource.IME_ONLY || b == null || (f.windowPane ?: a11y.paneForBounds(f.bounds)).isNullOrBlank())) return false
        Gateway.inputCommitEvidence.installRebuilt(rebuilt, approved.preview, approved.ocrBaseline, id, readbackVerified = true)
        Gateway.preparedTargetEvidence.installRebuilt(rebuilt, id, b)
        return true
    }

    private fun safetyContext(name: String, args: JSONObject, call: CallScope, policy: SafetyPolicy): SafetyContext {
        val a11y = GatewayA11yService.instance ?: return SafetyContext("", "", -1, foregroundKnown = false)
        val ctx = a11y.ctx(Gateway.caps())
        val pkg = ctx.optString("app"); val act = ctx.optString("activity"); val rev = ctx.optLong("revision", -1)
        val sameMulti = ctx.optString("window_topology") == "same_app_multi"
        if (!ctx.optBoolean("foreground_known", false)) return SafetyContext(pkg, act, rev, foregroundKnown = false, sameAppMultiWindow = sameMulti)
        val base = SafetyContext(pkg, act, rev, true, ctx.optString("foreground_identity_source") == "bootstrap", sameMulti)
        val target = when {
            name == "ui_action" -> resolveUiTarget(a11y, args, call, policy, base, pkg, sameMulti)
            name == "press_key" && args.optString("key").equals("enter", ignoreCase = true) -> UiTools.focusedInputSnapshot(a11y).let { f ->
                val b = f.bounds?.let(::boundsStr)
                SafetyTarget(
                    focusIdentity = f.identity, focusedInputBounds = b,
                    inputCommitEvidence = Gateway.inputCommitEvidence.current(f.identity, f.readableText),
                    preparedTargetEvidence = Gateway.preparedTargetEvidence.current(pkg, f.identity, b),
                    windowPane = (f.windowPane ?: a11y.paneForBounds(f.bounds)).takeIf { sameMulti },
                )
            }
            else -> null
        }
        return base.copy(target = target)
    }

    private fun resolveUiTarget(
        a11y: GatewayA11yService, args: JSONObject, call: CallScope, policy: SafetyPolicy, base: SafetyContext, pkg: String, sameMulti: Boolean,
    ): SafetyTarget {
        val origRef = args.getString("ref"); val action = args.optString("action"); var ref = origRef
        val resolved = try {
            val c = a11y.peekCachedRef(origRef)
            val nav = c != null && isExactNavFallbackEligible(policy, action, c.isOcrOnly, c.label, c.desc, boundsStr(c.bounds), c.source, c.pane.takeIf { sameMulti }, base, args)
            a11y.resolve(origRef, allowExactNavFallback = nav, hasProtectedKeyword = policy::containsProtectedActionKeyword)
        } catch (err: GatewayError) {
            if (err.code != ErrorCode.E_STALE_REF || !call.semanticIntentActive || call.contextReads <= 1) throw err
            val expT = call.initialUiLabelText.orEmpty(); val expD = call.initialUiLabelDesc.orEmpty()
            if (expT.isEmpty() && expD.isEmpty()) throw err
            val m = a11y.find(expT.ifEmpty { null }, null, expD.ifEmpty { null })
            val cands = (0 until m.length()).mapNotNull { i ->
                val o = m.optJSONObject(i) ?: return@mapNotNull null
                if (o.optString("text") != expT || o.optString("desc") != expD || (sameMulti && o.optString("pane") != call.targetWindowPane)) null
                else o.optString("ref").takeIf(String::isNotBlank)
            }
            if (cands.size != 1) throw err
            ref = cands.first()
            a11y.resolve(ref, allowExactNavFallback = false, hasProtectedKeyword = policy::containsProtectedActionKeyword)
        }
        val pane = resolved.pane.takeIf { sameMulti }
        var focusId: FocusIdentity? = null; var focusB: String? = null; var inputEv: InputCommitEvidence? = null; var prepEv: PreparedTargetEvidence? = null
        if (action in setOf("click", "long_click") && policy.isRetractableSendLabel(listOf(resolved.text, resolved.desc).filter(String::isNotBlank).joinToString(" "))) {
            val f = UiTools.focusedInputSnapshot(a11y)
            focusId = f.identity; focusB = f.bounds?.let(::boundsStr)
            inputEv = Gateway.inputCommitEvidence.current(focusId, f.readableText)
            prepEv = Gateway.preparedTargetEvidence.current(pkg, focusId, focusB)
            if (call.contextReads == 1 && prepEv == null && inputEv != null && focusId != null && FocusIdentity.boundsConsistent(focusId.source, focusB)) {
                a11y.currentSnapshotTitle(pane)?.let { prepEv = Gateway.preparedTargetEvidence.record(it.label, pkg, focusId, focusB) }
            }
        }
        val target = SafetyTarget(ref, resolved.text, resolved.desc, boundsStr(resolved.bounds), resolved.source, focusId, focusB, inputEv, prepEv, pane)
        if (resolved.usedExactNavFallback) { requireExactNavStillAllowed(policy, args, base.copy(target = target)); call.appendSafetyNote(OCR_REVERIFY_EXACT_NAV_NOTE) }
        return target
    }

    private fun executeValidated(spec: ToolSpec, args: JSONObject, ctx: SafetyContext, call: CallScope, policy: SafetyPolicy): JSONObject = when (spec.name) {
        "intent_send" -> IntentTools.intentSend(
            args.getString("action"), args.optString("uri").ifEmpty { null }, args.optJSONObject("extras"),
            args.optString("package").ifEmpty { null }, args.optString("component").ifEmpty { null }, call.intentObservation,
        )
        "ui_action" -> {
            val exp = ctx.target ?: throw GatewayError(ErrorCode.E_STALE_REF, "安全门未提供已复核的 UI 目标", "safety")
            val ref = exp.ref ?: args.getString("ref"); val act = args.getString("action")
            val allowNav = isExactNavFallbackEligible(policy, act, exp.source == "ocr", exp.text, exp.description, exp.bounds, exp.source, exp.windowPane, ctx, args)
            UiTools.uiAction(ref, act, JSONObject().put("text", args.optString("text")).put("direction", args.optString("direction", "forward")), exp, allowNav, policy::containsProtectedActionKeyword) { r ->
                requireExactNavStillAllowed(policy, args, ctx.copy(target = SafetyTarget(ref, r.text, r.desc, boundsStr(r.bounds), r.source, windowPane = r.pane.takeIf { ctx.sameAppMultiWindow })))
                call.appendSafetyNote(OCR_REVERIFY_EXACT_NAV_NOTE)
            }
        }
        "press_key" -> UiTools.pressKey(args.getString("key"), ctx.target?.focusIdentity, ctx.target?.inputCommitEvidence, ctx.target?.focusedInputBounds, ctx.target?.preparedTargetEvidence)
        "type_text" -> execTypeTextWithPreparedValidation(spec, args)
        else -> spec.handler(args)
    }

    private fun execTypeTextWithPreparedValidation(spec: ToolSpec, args: JSONObject): JSONObject {
        val expected = Gateway.preparedTargetEvidence.peekActive() ?: return spec.handler(args)
        val before = currentPreparedTarget()
        if (before != expected) {
            val why = preparedTargetDrift(expected)
            Gateway.preparedTargetEvidence.clear(); Gateway.inputCommitEvidence.clear()
            throw GatewayError(ErrorCode.E_STALE_REF, "type_text 前已准备目标已变化：$why", "safety", retryable = false)
        }
        return try {
            val res = spec.handler(args); val after = currentPreparedTarget()
            val input = after?.let { Gateway.inputCommitEvidence.current(it.identity) }
            if (!preparedTargetSurvivesTypeText(before, after, input, succeeded = true)) {
                val why = when {
                    after == null || after != before -> "已准备目标在输入后变化：${preparedTargetDrift(before)}"
                    input == null && before.identity.degraded -> "IME-only 降级链没有形成输入提交证据：输入栏 OCR 读回verified=${res.optBoolean("verified", false)}，实际读回「${res.optString("readback").take(24)}」，${res.optString("readback_geometry")}（读回不过就不记证据，见 design §3.5）"
                    input == null -> "输入后没有形成可用的输入提交证据"
                    else -> "输入证据身份与已准备目标不一致"
                }
                Gateway.preparedTargetEvidence.clear(); Gateway.inputCommitEvidence.clear()
                throw GatewayError(ErrorCode.E_STALE_REF, "type_text 后复核失败：$why", "safety", retryable = false)
            }
            res
        } catch (e: Throwable) { Gateway.preparedTargetEvidence.clear(); Gateway.inputCommitEvidence.clear(); throw e }
    }

    private fun captureConfirmCard(target: ConfirmCardTarget?): TestConfirmationCapture {
        val svc = GatewayA11yService.require(); var attempts = 0; var latest: Bitmap? = null; var visible = false
        while (attempts < 4) {
            if (++attempts > 1) SystemClock.sleep(400L)
            val bmp = try { svc.captureBitmap() } catch (e: GatewayError) {
                if (e.code == ErrorCode.E_RATE_LIMITED && attempts < 4) { SystemClock.sleep(900L); continue }
                if (latest == null) throw e else break
            }
            latest?.recycle(); latest = bmp
            visible = target != null && confirmCardVisibleInCapture(target, bmp.width, bmp.height, bmp::getPixel)
            if (visible || target == null) break
        }
        val bmp = latest ?: throw GatewayError(ErrorCode.E_CHANNEL_DOWN, "确认卡取证未取得任何截图", "overlay")
        val png = ByteArrayOutputStream().use { out ->
            if (!bmp.compress(Bitmap.CompressFormat.PNG, 100, out)) throw GatewayError(ErrorCode.E_CHANNEL_DOWN, "确认卡 PNG 编码失败", "overlay")
            out.toByteArray()
        }
        return TestConfirmationCapture(png, visible, attempts)
    }

    private fun ctxSnapshot() = (GatewayA11yService.instance?.ctx(Gateway.caps()) ?: JSONObject()
        .put("app", "").put("activity", "").put("foreground_known", false).put("revision", -1)
        .put("keyboard", JSONObject().put("visible", false).put("height", 0))
        .put("caps", JSONArray(Gateway.caps())).put("note", "a11y 未开启，ctx 降级")
        ).put("audit_write_failures", Gateway.audit.writeFailures)

    private fun preparedTargetDrift(exp: PreparedTargetEvidence): String {
        val a11y = GatewayA11yService.instance ?: return "无障碍服务不可用"
        val ctx = runCatching { a11y.ctx(Gateway.caps()) }.getOrNull() ?: return "无法读取前台上下文"
        if (!ctx.optBoolean("foreground_known", false)) return "前台身份未知"
        val f = UiTools.focusedInputSnapshot(a11y); val b = f.bounds?.let(::boundsStr)
        return buildList {
            val pkg = ctx.optString("app"); if (pkg != exp.packageName) add("前台包 ${exp.packageName} → $pkg")
            when (val id = f.identity) {
                null -> add("当前取不到任何焦点输入身份（IME 会话可能已结束）")
                else -> when {
                    id.source != exp.identity.source -> add("身份来源 ${exp.identity.source} → ${id.source}")
                    id.imeSessionId != exp.identity.imeSessionId -> add("IME 会话 ${exp.identity.imeSessionId} → ${id.imeSessionId}")
                    id.a11yInputId != exp.identity.a11yInputId -> add("a11y 节点 ${exp.identity.a11yInputId} → ${id.a11yInputId}")
                    id.cursorAnchorWindowId != exp.identity.cursorAnchorWindowId -> add("光标锚点窗口 ${exp.identity.cursorAnchorWindowId} → ${id.cursorAnchorWindowId}")
                }
            }
            if (b != exp.bounds) add("焦点位置 ${exp.bounds} → $b")
        }.ifEmpty { listOf("身份逐项一致但短时目标已过期（TTL）") }.joinToString("；")
    }

    private fun currentPreparedTarget(): PreparedTargetEvidence? {
        val a11y = GatewayA11yService.instance ?: return null.also { Gateway.preparedTargetEvidence.clear() }
        val ctx = a11y.ctx(Gateway.caps())
        if (!ctx.optBoolean("foreground_known", false)) return null.also { Gateway.preparedTargetEvidence.clear() }
        val f = UiTools.focusedInputSnapshot(a11y)
        return Gateway.preparedTargetEvidence.current(ctx.optString("app"), f.identity, f.bounds?.let(::boundsStr))
    }

    private fun boundsStr(r: Rect) = "[${r.left},${r.top}][${r.right},${r.bottom}]"
}
