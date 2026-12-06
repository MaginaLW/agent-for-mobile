package dev.magina.gateway.macro

import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import org.json.JSONArray
import org.json.JSONObject

/** 判定可选步骤失败是否允许跳过（安全终态永不跳过；wait_for 仅豁免白名单条件的 a11y condition_timeout）。 */
internal fun canSkipOptionalFailure(step: MacroStepSpec, errCode: String, errChannel: String, errExtra: JSONObject?): Boolean {
    if (!step.optional || errCode in MacroContract.SAFETY_TERMINAL_ERROR_CODES) return false
    return when (step.tool) {
        "ui_find" -> errCode == ErrorCode.E_NOT_FOUND.name
        "wait_for" -> step.argsTemplate.optString("condition").trim() in MacroContract.OPTIONAL_WAIT_CONDITIONS &&
            errCode == ErrorCode.E_TIMEOUT.name && errChannel == "a11y" && errExtra?.optString("timeout_kind") == "condition_timeout"
        else -> false
    }
}

/** 生产宏确定性执行器：每步经 stepExecutor 走统一黑名单/SafetyGate/ConfirmOverlay/Audit。 */
internal class MacroEngine(
    private val catalog: MacroCatalog,
    private val isBlockedApp: (String?) -> Boolean,
    private val loginWallKeywordsForPackage: (String) -> List<String>,
    private val stepExecutor: (toolName: String, args: JSONObject) -> JSONObject,
) {
    fun run(args: JSONObject): JSONObject {
        val unknownTop = args.keys().asSequence().filter { it !in setOf("name", "params") }.toList()
        if (unknownTop.isNotEmpty()) throw invalidArg("skill_macro_exec 不接受未声明字段：${unknownTop.joinToString(",")}")
        val name = (args.opt("name") as? String)?.trim().orEmpty()
        if (name.isEmpty()) throw invalidArg("skill_macro_exec 缺少必填参数 name")
        val paramsObj = when (val raw = args.opt("params")) {
            null, JSONObject.NULL -> JSONObject()
            is JSONObject -> raw
            else -> throw invalidArg("skill_macro_exec params 必须为 JSON 对象")
        }
        val (spec, boundParams) = if (name == MacroCatalog.GENERIC_READONLY_PREPARE_ID && catalog.hasGenericReadonlyPrepare()) {
            val extra = paramsObj.keys().asSequence().toSet() - setOf("app")
            if (extra.isNotEmpty()) throw invalidArg("宏 ${MacroCatalog.GENERIC_READONLY_PREPARE_ID} 不接受未声明参数：${extra.sorted().joinToString(",")}")
            val rawApp = paramsObj.opt("app")
            if (rawApp == null || rawApp == JSONObject.NULL) throw invalidArg("宏 ${MacroCatalog.GENERIC_READONLY_PREPARE_ID} 缺少必填参数：app")
            if (rawApp !is String) throw invalidArg("宏 ${MacroCatalog.GENERIC_READONLY_PREPARE_ID} 参数 app 必须为字符串")
            catalog.resolveGenericReadonlyPrepare(rawApp) to emptyMap()
        } else {
            val found = catalog.find(name) ?: throw GatewayError(
                ErrorCode.E_INVALID_ARG, "未注册的生产宏：$name", channel = "macro", retryable = false,
                fallback = "先调用 skill_macro_list 查看已注册宏名称与参数",
            )
            if (isBlockedApp(found.expectPackage)) throw GatewayError(
                ErrorCode.E_BLOCKED, "宏目标应用（${found.expectPackage}）属于敏感黑名单，拒绝执行", channel = "safety", retryable = false,
            )
            found to bindAndValidateParams(found, paramsObj)
        }

        val completed = ArrayList<String>()
        val skipped = ArrayList<String>()
        val savedRefs = LinkedHashMap<String, String>()
        var finalSnapshot: JSONObject? = null
        var stepsExecuted = 0

        fun handoff(stepId: String, code: String, reason: String, blocker: Boolean, hint: String, ctx: JSONObject, pkg: String, data: JSONObject? = null) =
            JSONObject()
                .put("status", "handoff_required").put("handoff_allowed", true).put("macro_id", spec.id)
                .put("steps_executed", stepsExecuted).put("completed_steps", JSONArray(completed))
                .put("skipped_steps", JSONArray(skipped)).put("failed_step", stepId)
                .put("failure_code", code).put("failure_reason", reason)
                .put("blocker_detected", blocker).put("next_hint", hint)
                .put("context_summary", buildContextSummary(ctx, pkg, data))

        for (step in spec.steps) {
            if (step.skipIfRefMissing && MacroContract.extractReferencedRefSlots(step.argsTemplate).any { it !in savedRefs }) {
                skipped.add(step.id); continue
            }
            val resolvedArgs = MacroContract.renderArgs(step.argsTemplate, boundParams, savedRefs)
            val env = try {
                stepsExecuted++
                stepExecutor(step.tool, resolvedArgs)
            } finally {
                if (step.tool in MacroContract.MUTATING_STEP_TOOLS) savedRefs.clear()
            }

            val ctx = env.optJSONObject("ctx") ?: JSONObject()
            if (env.opt("ok") != true) {
                val err = env.optJSONObject("error") ?: JSONObject()
                val errCode = err.optString("code", ErrorCode.E_INTERNAL.name)
                val errMsg = err.optString("message", "步骤执行失败")
                val errChannel = err.optString("channel", "macro")
                val errFallback = err.optString("fallback")
                val errExtra = err.optJSONObject("extra")
                if (errCode in MacroContract.SAFETY_TERMINAL_ERROR_CODES) {
                    val codeEnum = runCatching { ErrorCode.valueOf(errCode) }.getOrDefault(ErrorCode.E_BLOCKED)
                    val extra = JSONObject().put("macro_id", spec.id).put("failed_step", step.id)
                        .put("completed_steps", JSONArray(completed)).put("handoff_allowed", false)
                    throw GatewayError(
                        codeEnum, "宏 ${spec.id} 在步骤 ${step.id} 触发安全终态（$errCode）：$errMsg",
                        errChannel.ifEmpty { "safety" }, false,
                        errFallback.ifEmpty { "按站规立即停下并报告失败，不得重试或换路" }, extra,
                    )
                }
                val actualPkg = errExtra?.optString("actual_package").orEmpty().ifEmpty { ctx.optString("app") }
                val ctxApp = ctx.optString("app")
                if (isBlockedApp(actualPkg) || isBlockedApp(ctxApp)) {
                    val blockedPkg = actualPkg.takeIf(isBlockedApp) ?: ctxApp
                    val extra = JSONObject().put("macro_id", spec.id).put("failed_step", step.id)
                        .put("completed_steps", JSONArray(completed)).put("handoff_allowed", false)
                        .put("actual_package", blockedPkg)
                    throw GatewayError(
                        ErrorCode.E_BLOCKED, "宏 ${spec.id} 在步骤 ${step.id} 前台落入敏感黑名单（$blockedPkg），立即中止",
                        "safety", false, "按站规立即停下并报告失败，不得跳过或重试", extra,
                    )
                }
                val blocker = actualPkg == APPFILTER_PKG || ctxApp == APPFILTER_PKG
                if (!blocker && canSkipOptionalFailure(step, errCode, errChannel, errExtra)) { skipped.add(step.id); continue }
                return handoff(
                    step.id, errCode, errMsg, blocker,
                    if (blocker) APPFILTER_HINT else errFallback.ifEmpty { "请由大脑从当前页面断点接管继续操作" },
                    ctx, actualPkg,
                )
            }

            val data = env.optJSONObject("data") ?: JSONObject()
            val observedPkg = data.optString("actual_package").trim()
                .ifEmpty { data.optString("package").trim() }.ifEmpty { ctx.optString("app").trim() }
            val okCtxApp = ctx.optString("app").trim()
            if (isBlockedApp(observedPkg) || isBlockedApp(okCtxApp)) {
                val blockedPkg = observedPkg.takeIf(isBlockedApp) ?: okCtxApp
                val extra = JSONObject().put("macro_id", spec.id).put("failed_step", step.id)
                    .put("completed_steps", JSONArray(completed)).put("handoff_allowed", false)
                    .put("actual_package", blockedPkg)
                throw GatewayError(
                    ErrorCode.E_BLOCKED, "宏 ${spec.id} 在步骤 ${step.id} 前台落入敏感黑名单（$blockedPkg），立即中止",
                    "safety", false, "按站规立即停下并报告失败，不得继续或跳过", extra,
                )
            }
            if (observedPkg == APPFILTER_PKG || okCtxApp == APPFILTER_PKG) {
                return handoff(step.id, "SYSTEM_BLOCKER", "步骤 ${step.id} 检测到系统拦截弹窗（$APPFILTER_PKG）", true, APPFILTER_HINT, ctx, APPFILTER_PKG, data)
            }

            step.handoffIfForegroundIs?.takeIf { observedPkg == it }?.let { targetFg ->
                val reason = step.handoffReason ?: "当前前台已在 $targetFg，交由大脑按目标页站内入口接管"
                return handoff(step.id, "HANDOFF_PRECONDITION", reason, false, reason, ctx, observedPkg, data)
            }
            step.assertions?.let { a ->
                checkAssertions(spec, step, a, data, observedPkg)?.let { v ->
                    return handoff(step.id, v.code, v.reason, v.blocker, v.hint, ctx, observedPkg, data)
                }
            }
            step.saveRef?.let { slot ->
                val matches = data.optJSONArray("matches")
                if (matches != null && matches.length() == 1) {
                    matches.getJSONObject(0).optString("ref").trim().takeIf(String::isNotEmpty)?.let { savedRefs[slot] = it }
                }
            }
            if (step.captureAsFinalSnapshot) finalSnapshot = JSONObject(data.toString())
            completed.add(step.id)
        }

        return JSONObject()
            .put("status", "completed").put("macro_id", spec.id).put("app", spec.app)
            .put("expect_package", spec.expectPackage).put("steps_executed", stepsExecuted)
            .put("completed_steps", JSONArray(completed)).put("skipped_steps", JSONArray(skipped))
            .put("summary", "宏 ${spec.id} 已完成全部前置步骤（跳过 ${skipped.size} 步）")
            .apply { finalSnapshot?.let { put("final_snapshot", it) } }
    }

    private fun bindAndValidateParams(spec: MacroSpec, paramsObj: JSONObject): Map<String, String> {
        val extra = paramsObj.keys().asSequence().toSet() - spec.params.keys
        if (extra.isNotEmpty()) throw invalidArg("宏 ${spec.id} 不接受未声明参数：${extra.sorted().joinToString(",")}")
        val bound = LinkedHashMap<String, String>()
        for ((name, rule) in spec.params) {
            val raw = paramsObj.opt(name)
            if (raw == null || raw == JSONObject.NULL) {
                if (rule.required) throw invalidArg("宏 ${spec.id} 缺少必填参数：$name") else continue
            }
            if (raw !is String) throw invalidArg("宏 ${spec.id} 参数 $name 必须为字符串")
            val v = raw.trim()
            if (v.length !in rule.minLength..rule.maxLength) throw invalidArg("宏 ${spec.id} 参数 $name 长度需在 ${rule.minLength}..${rule.maxLength} 之间")
            bound[name] = v
        }
        return bound
    }

    private data class Violation(val code: String, val reason: String, val blocker: Boolean, val hint: String)

    private fun checkAssertions(spec: MacroSpec, step: MacroStepSpec, a: MacroAssertions, data: JSONObject, pkg: String): Violation? {
        if (pkg in a.notPackages) {
            val b = pkg == APPFILTER_PKG
            return Violation(if (b) "SYSTEM_BLOCKER" else "ASSERTION_FAILED", "步骤 ${step.id} 前台落入受阻包名：$pkg", b,
                if (b) APPFILTER_HINT else "请检查当前前台包名 $pkg 后由大脑接管")
        }
        a.packageEquals?.takeIf { pkg != it }?.let { exp ->
            val b = pkg == APPFILTER_PKG
            return Violation("PACKAGE_MISMATCH", "步骤 ${step.id} 预期前台 $exp，实际为 ${pkg.ifEmpty { "<unknown>" }}", b,
                if (b) APPFILTER_HINT else "请先核对当前前台状态后由大脑接管")
        }
        if (a.blockingOverlayFalse && data.optBoolean("blocking_overlay", false)) {
            return Violation("BLOCKING_OVERLAY", "步骤 ${step.id} 检测到页面存在遮挡弹窗（blocking_overlay=true）", true, "出现页面遮挡，请立即停止或由大脑按站规核对处理")
        }
        if (a.noLoginWall) {
            val keywords = loginWallKeywordsForPackage(spec.expectPackage).filter(String::isNotBlank)
            val elements = if (keywords.isNotEmpty()) data.optJSONArray("elements") else null
            if (elements != null) {
                for (i in 0 until elements.length()) {
                    val el = elements.optJSONObject(i) ?: continue
                    val t = el.optString("text"); val d = el.optString("desc")
                    keywords.firstOrNull { t.contains(it) || d.contains(it) }?.let { hit ->
                        return Violation("LOGIN_WALL", "步骤 ${step.id} 检测到登录墙关键词「$hit」", true, "命中账号登录墙，请立即停止并报告（绝不代登录或处理验证码）")
                    }
                }
            }
        }
        a.minMatches?.let { min ->
            val count = data.optJSONArray("matches")?.length() ?: 0
            if (count < min) return Violation("ASSERTION_FAILED", "步骤 ${step.id} 匹配元素数 $count < $min", false, "目标元素未匹配足够数量，交由大脑接管")
        }
        return null
    }

    private fun buildContextSummary(ctx: JSONObject, pkg: String, data: JSONObject?) = JSONObject()
        .put("package", pkg.ifEmpty { ctx.optString("app") }).put("activity", ctx.optString("activity"))
        .put("foreground_known", ctx.optBoolean("foreground_known", false))
        .put("window_topology", ctx.optString("window_topology"))
        .apply {
            data?.takeIf { it.has("blocking_overlay") }?.let { put("blocking_overlay", it.optBoolean("blocking_overlay", false)) }
            data?.takeIf { it.has("count") }?.let { put("element_count", it.optInt("count", 0)) }
        }

    private fun invalidArg(msg: String) = GatewayError(ErrorCode.E_INVALID_ARG, msg, channel = "macro", retryable = false)

    private companion object {
        const val APPFILTER_PKG = "com.vivo.appfilter"
        const val APPFILTER_HINT = "当前停在系统拦截弹窗（$APPFILTER_PKG），请立即停止并交现场用户处理"
    }
}
