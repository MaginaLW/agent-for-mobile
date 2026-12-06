package dev.magina.gateway.macro

import android.content.Context
import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import java.nio.charset.StandardCharsets

internal data class MacroParamSpec(val name: String, val type: String, val required: Boolean, val minLength: Int, val maxLength: Int)

internal data class MacroAssertions(
    val packageEquals: String? = null,
    val notPackages: List<String> = emptyList(),
    val blockingOverlayFalse: Boolean = false,
    val noLoginWall: Boolean = false,
    val minMatches: Int? = null,
)

internal data class MacroStepSpec(
    val id: String,
    val tool: String,
    val argsTemplate: JSONObject,
    val optional: Boolean = false,
    val saveRef: String? = null,
    val skipIfRefMissing: Boolean = false,
    val handoffIfForegroundIs: String? = null,
    val handoffReason: String? = null,
    val captureAsFinalSnapshot: Boolean = false,
    val assertions: MacroAssertions? = null,
)

internal data class MacroSpec(
    val id: String,
    val version: Int,
    val app: String,
    val expectPackage: String,
    val description: String,
    val readonly: Boolean,
    val verified: String,
    val params: Map<String, MacroParamSpec>,
    val steps: List<MacroStepSpec>,
)

/** 生产声明式宏目录（数据源 assets/skillpack/macros/，与 debug P0 宏隔离）。 */
class MacroCatalog internal constructor(
    rawMacros: List<JSONObject>,
    private val isBlockedApp: (String?) -> Boolean,
    private val registeredAliases: Map<String, String>,
) {
    internal constructor(
        rawMacros: List<JSONObject>,
        isBlockedApp: (String?) -> Boolean,
    ) : this(rawMacros, isBlockedApp, emptyMap())

    constructor(
        context: Context,
        isBlockedApp: (String?) -> Boolean,
        registeredAliases: Map<String, String> = emptyMap(),
    ) : this(loadFromAssets(context), isBlockedApp, registeredAliases)

    internal val macrosById: Map<String, MacroSpec> = LinkedHashMap<String, MacroSpec>().apply {
        for (raw in rawMacros) {
            val parsed = MacroContract.parseMacroSpec(raw, isBlockedApp)
            require(parsed.id != GENERIC_READONLY_PREPARE_ID) { "静态宏不得占用保留 id：$GENERIC_READONLY_PREPARE_ID" }
            require(!containsKey(parsed.id)) { "存在重复宏定义：${parsed.id}" }
            put(parsed.id, parsed)
        }
    }

    internal fun find(id: String): MacroSpec? = macrosById[id]
    internal fun all(): List<MacroSpec> = macrosById.values.toList()
    internal fun hasGenericReadonlyPrepare(): Boolean = registeredAliases.isNotEmpty()

    internal fun resolveGenericReadonlyPrepare(appQuery: String): MacroSpec {
        val q = appQuery.trim()
        if (q.isEmpty() || q.length > 96) throw GatewayError(
            ErrorCode.E_INVALID_ARG, "宏 $GENERIC_READONLY_PREPARE_ID 参数 app 长度需在 1..96 之间",
            channel = "macro", retryable = false,
        )
        val resolved = registeredAliases[q]?.let { q to it }
            ?: registeredAliases.entries.firstOrNull { it.value == q }?.let { it.key to it.value }
        if (resolved == null) {
            if (isBlockedApp(q)) throw GatewayError(
                ErrorCode.E_BLOCKED, "宏目标应用（$q）属于敏感黑名单，拒绝执行",
                channel = "safety", retryable = false,
            )
            throw GatewayError(
                ErrorCode.E_INVALID_ARG, "目标应用未在技能包 aliases 登记：$q",
                channel = "macro", retryable = false,
                fallback = "先调用 skillpack_lookup() 查看已登记应用别名与包名",
            )
        }
        val (canonicalAlias, canonicalPkg) = resolved
        if (isBlockedApp(canonicalPkg)) throw GatewayError(
            ErrorCode.E_BLOCKED, "宏目标应用（$canonicalPkg）属于敏感黑名单，拒绝执行",
            channel = "safety", retryable = false,
        )
        if (canonicalPkg == SETTINGS_PACKAGE) throw GatewayError(
            ErrorCode.E_BLOCKED, "系统设置禁止通过通用 UI 前置宏拉起（OriginOS 会触发安全中心撤销无障碍）",
            channel = "safety", retryable = false,
            fallback = "改用 settings_state_readonly_check 或 system_get_state",
        )
        val rawSpec = JSONObject()
            .put("id", GENERIC_READONLY_PREPARE_ID)
            .put("version", 1)
            .put("app", canonicalAlias)
            .put("expect_package", canonicalPkg)
            .put("description", "通用只读前置宏：绑定 $canonicalAlias（$canonicalPkg）并采集完整快照。")
            .put("readonly", true)
            .put("verified", "")
            .put("params", JSONObject())
            .put(
                "steps",
                JSONArray()
                    .put(
                        JSONObject().put("id", "check_foreground").put("tool", "foreground_app").put("args", JSONObject())
                            .put("assertions", JSONObject().put("not_packages", JSONArray().put("com.vivo.appfilter"))),
                    )
                    .put(
                        JSONObject().put("id", "launch_app").put("tool", "app_launch")
                            .put("args", JSONObject().put("name", canonicalAlias)),
                    )
                    .put(
                        JSONObject().put("id", "wait_app_foreground").put("tool", "wait_for")
                            .put("args", JSONObject().put("condition", "app_foreground").put("package", canonicalPkg).put("timeout_ms", 5000)),
                    )
                    .put(
                        JSONObject().put("id", "wait_app_settle").put("tool", "wait_for")
                            .put("args", JSONObject().put("condition", "idle").put("quiet_ms", 800).put("timeout_ms", 3500))
                            .put("optional", true),
                    )
                    .put(
                        JSONObject().put("id", "read_app_snapshot").put("tool", "ui_snapshot")
                            .put("args", JSONObject().put("scope", "full"))
                            .put("capture_as_final_snapshot", true)
                            .put(
                                "assertions",
                                JSONObject().put("package_equals", canonicalPkg)
                                    .put("blocking_overlay_false", true).put("no_login_wall", true),
                            ),
                    ),
            )
        return MacroContract.parseMacroSpec(rawSpec, isBlockedApp)
    }

    fun listForBrain(): JSONObject {
        val items = JSONArray()
        for (spec in macrosById.values) {
            val paramsObj = JSONObject().apply {
                spec.params.values.forEach { p ->
                    put(p.name, JSONObject().put("type", p.type).put("required", p.required).put("min_length", p.minLength).put("max_length", p.maxLength))
                }
            }
            items.put(
                JSONObject()
                    .put("id", spec.id).put("version", spec.version).put("app", spec.app)
                    .put("expect_package", spec.expectPackage).put("description", spec.description)
                    .put("readonly", spec.readonly).put("verified", spec.verified)
                    .put("status", if (spec.verified.isNotEmpty()) "verified" else "candidate_unverified")
                    .put("params", paramsObj).put("step_count", spec.steps.size),
            )
        }
        if (hasGenericReadonlyPrepare()) {
            items.put(
                JSONObject()
                    .put("id", GENERIC_READONLY_PREPARE_ID)
                    .put("version", 1)
                    .put("app", "任意已登记非黑名单应用")
                    .put("expect_package", "")
                    .put("description", "通用只读前置宏：唯一绑定已登记非黑名单应用，检查无系统拦截后拉起应用、等待前台并可选等待稳定，最后采集完整快照交回大脑（含遮挡与登录墙断言）；验证态按各 App 的 app_guides.verified 独立记账。")
                    .put("readonly", true)
                    .put("verified", "")
                    .put("status", "candidate_unverified")
                    .put(
                        "params",
                        JSONObject().put(
                            "app",
                            JSONObject().put("type", "string").put("required", true).put("min_length", 1).put("max_length", 96),
                        ),
                    )
                    .put("step_count", 5),
            )
        }
        return JSONObject().put("count", items.length()).put("macros", items)
    }

    internal companion object {
        const val GENERIC_READONLY_PREPARE_ID = "app_readonly_prepare"
        private const val SETTINGS_PACKAGE = "com.android.settings"

        fun loadFromAssets(context: Context): List<JSONObject> {
            val files = JSONObject(context.assets.open("skillpack/macros/index.json").readBytes().decodeToString()).getJSONArray("files")
            require(files.length() > 0) { "skillpack/macros/index.json files 不得为空" }
            return (0 until files.length()).map { i ->
                val name = files.getString(i).trim()
                require(name.isNotEmpty() && '/' !in name && '\\' !in name) { "非法宏文件名：$name" }
                JSONObject(context.assets.open("skillpack/macros/$name").readBytes().decodeToString())
            }
        }
    }
}

internal object MacroContract {
    val ALLOWED_STEP_TOOLS = setOf(
        "foreground_app", "system_get_state", "notifications_list", "skillpack_lookup",
        "app_launch", "open_uri", "wait_for", "ui_snapshot", "ui_find", "ui_action", "type_text", "press_key",
    )
    val MUTATING_STEP_TOOLS = setOf("app_launch", "open_uri", "ui_action", "type_text", "press_key")
    val OPTIONAL_WAIT_CONDITIONS = setOf("idle", "text_appears")
    val SAFETY_TERMINAL_ERROR_CODES = setOf(
        ErrorCode.E_BLOCKED.name, ErrorCode.E_CONFIRM_REQUIRED.name,
        ErrorCode.E_CONFIRM_TIMEOUT.name, ErrorCode.E_STALE_REF.name, ErrorCode.E_PERM_MISSING.name,
    )

    private val ID_REGEX = Regex("^[a-z0-9_]+$")
    private val DATE_REGEX = Regex("^\\d{4}-\\d{2}-\\d{2}$")
    private val TEMPLATE_REGEX = Regex("\\{\\{([^}]+)\\}\\}")
    private val PARAM_TOKEN_REGEX = Regex("^[a-zA-Z0-9_]+(\\|urlencode)?$")
    private val REF_TOKEN_REGEX = Regex("^ref:[a-zA-Z0-9_]+$")

    fun parseMacroSpec(json: JSONObject, isBlockedApp: (String?) -> Boolean): MacroSpec {
        val id = json.optString("id").trim().also { require(it.isNotEmpty() && ID_REGEX.matches(it)) { "宏 id 非法：$it" } }
        val version = json.optInt("version", 0).also { require(it >= 1) { "宏 $id version 必须 >= 1" } }
        val app = json.optString("app").trim().also { require(it.isNotEmpty()) { "宏 $id 缺少 app" } }
        val expectPkg = json.optString("expect_package").trim().also {
            require(it.isNotEmpty()) { "宏 $id 缺少 expect_package" }
            require(!isBlockedApp(it)) { "宏 $id 的 expect_package 命中黑名单：$it" }
        }
        val desc = json.optString("description").trim().also { require(it.isNotEmpty()) { "宏 $id 缺少 description" } }
        val verified = json.optString("verified").trim().also {
            require(it.isEmpty() || DATE_REGEX.matches(it)) { "宏 $id verified 格式非法：$it" }
        }

        val params = LinkedHashMap<String, MacroParamSpec>()
        json.optJSONObject("params")?.let { po ->
            for (name in po.keys()) {
                val p = po.getJSONObject(name)
                val type = p.optString("type", "string").also { require(it == "string") { "宏 $id 参数 $name 暂仅支持 string 类型" } }
                val minLen = p.optInt("min_length", 1); val maxLen = p.optInt("max_length", 128)
                require(minLen >= 0 && maxLen >= minLen) { "宏 $id 参数 $name 长度约束非法" }
                params[name] = MacroParamSpec(name, type, p.optBoolean("required", true), minLen, maxLen)
            }
        }

        val stepsArr = json.optJSONArray("steps")
        require(stepsArr != null && stepsArr.length() > 0) { "宏 $id steps 不能为空" }
        val stepIds = HashSet<String>()
        val declaredRefs = HashSet<String>()
        val steps = (0 until stepsArr.length()).map { i ->
            val s = stepsArr.getJSONObject(i)
            val stepId = s.optString("id").trim()
            require(stepId.isNotEmpty() && ID_REGEX.matches(stepId)) { "宏 $id 第 $i 步 id 非法：$stepId" }
            require(stepIds.add(stepId)) { "宏 $id 存在重复步骤 id：$stepId" }
            val tool = s.optString("tool").trim()
            require(tool in ALLOWED_STEP_TOOLS) { "宏 $id 步骤 $stepId 工具不在白名单：$tool" }
            val argsTpl = s.optJSONObject("args") ?: JSONObject()

            val referencedRefs = LinkedHashSet<String>()
            walkStrings(argsTpl) { str ->
                TEMPLATE_REGEX.findAll(str).forEach { m ->
                    val tok = m.groupValues[1].trim()
                    when {
                        REF_TOKEN_REGEX.matches(tok) -> referencedRefs.add(tok.removePrefix("ref:"))
                        PARAM_TOKEN_REGEX.matches(tok) -> {
                            val pName = tok.substringBefore('|')
                            require(pName in params) { "宏 $id 步骤 $stepId 引用了未声明参数：$pName" }
                        }
                        else -> throw IllegalArgumentException("宏 $id 步骤 $stepId 包含非法模板表达式：{{$tok}}")
                    }
                }
            }
            referencedRefs.forEach { slot -> require(slot in declaredRefs) { "宏 $id 步骤 $stepId 引用了未由前序步骤 save_ref 声明的槽位：$slot" } }
            val skipMissing = s.optBoolean("skip_if_ref_missing", false)
            if (skipMissing) require(referencedRefs.isNotEmpty()) { "宏 $id 步骤 $stepId 启用 skip_if_ref_missing 但 args 未引用任何 {{ref:...}} 槽位" }

            val saveRef = s.optString("save_ref").trim().takeIf(String::isNotEmpty)?.also {
                require(tool == "ui_find") { "宏 $id 步骤 $stepId 仅 ui_find 允许 save_ref" }
                declaredRefs.add(it)
            }
            val optional = s.optBoolean("optional", false)
            val captureFinal = s.optBoolean("capture_as_final_snapshot", false)
            if (optional) {
                require(!captureFinal) { "宏 $id 步骤 $stepId 不允许同时设置 optional=true 与 capture_as_final_snapshot=true" }
                val okWait = tool == "wait_for" && argsTpl.optString("condition").trim() in OPTIONAL_WAIT_CONDITIONS
                require(tool == "ui_find" || okWait) { "宏 $id 步骤 $stepId 仅允许 ui_find 或 wait_for(idle/text_appears) 设置 optional=true：$tool" }
            }
            val assertions = s.optJSONObject("assertions")?.let { a ->
                MacroAssertions(
                    packageEquals = a.optString("package_equals").trim().takeIf(String::isNotEmpty),
                    notPackages = a.optJSONArray("not_packages")?.let { arr -> (0 until arr.length()).map(arr::getString) }.orEmpty(),
                    blockingOverlayFalse = a.optBoolean("blocking_overlay_false", false),
                    noLoginWall = a.optBoolean("no_login_wall", false),
                    minMatches = if (a.has("min_matches")) a.getInt("min_matches") else null,
                )
            }
            MacroStepSpec(
                stepId, tool, argsTpl, optional, saveRef, skipMissing,
                s.optString("handoff_if_foreground_is").trim().takeIf(String::isNotEmpty),
                s.optString("handoff_reason").trim().takeIf(String::isNotEmpty),
                captureFinal, assertions,
            )
        }
        return MacroSpec(id, version, app, expectPkg, desc, json.optBoolean("readonly", false), verified, params, steps)
    }

    fun extractReferencedRefSlots(template: JSONObject): Set<String> = LinkedHashSet<String>().also { out ->
        walkStrings(template) { str ->
            TEMPLATE_REGEX.findAll(str).forEach { m ->
                val tok = m.groupValues[1].trim()
                if (REF_TOKEN_REGEX.matches(tok)) out.add(tok.removePrefix("ref:"))
            }
        }
    }

    fun renderArgs(template: JSONObject, params: Map<String, String>, savedRefs: Map<String, String>): JSONObject =
        transformJson(template) { renderTemplate(it, params, savedRefs) } as JSONObject

    fun renderTemplate(raw: String, params: Map<String, String>, savedRefs: Map<String, String>): String =
        TEMPLATE_REGEX.replace(raw) { m ->
            val tok = m.groupValues[1].trim()
            when {
                tok.startsWith("ref:") -> {
                    val slot = tok.removePrefix("ref:")
                    savedRefs[slot] ?: throw GatewayError(ErrorCode.E_STALE_REF, "宏引用槽位 $slot 缺失或已在前序写操作后失效", channel = "macro", retryable = false)
                }
                tok.endsWith("|urlencode") -> {
                    val name = tok.removeSuffix("|urlencode")
                    val v = params[name] ?: throw GatewayError(ErrorCode.E_INVALID_ARG, "缺少宏参数：$name", channel = "macro", retryable = false)
                    URLEncoder.encode(v, StandardCharsets.UTF_8.name()).replace("+", "%20")
                }
                else -> params[tok] ?: throw GatewayError(ErrorCode.E_INVALID_ARG, "缺少宏参数：$tok", channel = "macro", retryable = false)
            }
        }

    private fun walkStrings(value: Any?, visit: (String) -> Unit) {
        when (value) {
            is JSONObject -> for (k in value.keys()) walkStrings(value.opt(k), visit)
            is JSONArray -> for (i in 0 until value.length()) walkStrings(value.opt(i), visit)
            is String -> visit(value)
        }
    }

    private fun transformJson(value: Any?, mapString: (String) -> String): Any? = when (value) {
        is JSONObject -> JSONObject().apply { for (k in value.keys()) put(k, transformJson(value.opt(k), mapString)) }
        is JSONArray -> JSONArray().apply { for (i in 0 until value.length()) put(transformJson(value.opt(i), mapString)) }
        is String -> mapString(value)
        else -> value
    }
}
