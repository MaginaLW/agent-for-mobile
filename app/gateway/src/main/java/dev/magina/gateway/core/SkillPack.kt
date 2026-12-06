package dev.magina.gateway.core

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

/** 执行器侧技能包：深链注册表、app 别名、分享组件、安全词表与应用前置守卫。 */
class SkillPack internal constructor(
    appsJson: JSONObject,
    deeplinksJson: JSONObject,
    safetyJson: JSONObject,
) {
    constructor(context: Context) : this(
        loadAsset(context, "apps.json"),
        loadAsset(context, "deeplinks.json"),
        loadAsset(context, "safety.json"),
    )

    data class DeepLink(val prefix: String, val app: String, val expectPackage: String, val note: String, val verified: String)
    data class UnreliableSettingsAction(val action: String, val deviceScope: String, val fallback: String, val verified: String)
    data class AppGuide(
        val packageName: String,
        val app: String,
        val knownBlockers: List<String>,
        val loginWallKeywords: List<String>,
        val preGuards: List<String>,
        val postLaunchGuards: List<String>,
        val readonlyRules: List<String>,
        val preferApiFirst: List<String>,
        val verified: String = "",
    )

    val deeplinks: List<DeepLink>
    val appAliases: Map<String, String>
    val shareComponents: Map<String, String>
    val shareLandingActivities: Map<String, List<String>>
    val unreliableSettingsActions: List<UnreliableSettingsAction>
    val appGuides: Map<String, AppGuide>
    val dangerWords: List<String>
    val actionConfirmWords: List<String>
    val sendWords: List<String>
    val blockedAppPrefixes: List<String>
    val sensitiveTargets: List<String>

    init {
        val dl = deeplinksJson.getJSONArray("entries")
        deeplinks = (0 until dl.length()).map { i ->
            dl.getJSONObject(i).let {
                DeepLink(it.getString("prefix"), it.optString("app"), it.optString("expect_package"), it.optString("note"), it.optString("verified"))
            }
        }
        appAliases = stringMap(appsJson.getJSONObject("aliases"))
        shareComponents = stringMap(appsJson.getJSONObject("share_components"))
        shareLandingActivities = appsJson.optJSONObject("share_landing_activities")?.let { o ->
            o.keys().asSequence().associateWith { k ->
                stringList(o.getJSONArray(k)).also { require(it.isNotEmpty()) { "share_landing_activities[$k] 不得为空数组" } }
            }
        }.orEmpty()
        unreliableSettingsActions = appsJson.optJSONArray("unreliable_settings_actions")?.let { arr ->
            (0 until arr.length()).map { i ->
                arr.getJSONObject(i).let {
                    UnreliableSettingsAction(it.getString("action"), it.optString("device_scope"), it.optString("fallback"), it.optString("verified"))
                }
            }
        }.orEmpty()
        appGuides = appsJson.optJSONObject("app_guides")?.let { o ->
            o.keys().asSequence().associateWith { pkg ->
                val g = o.getJSONObject(pkg)
                val verified = g.optString("verified").trim().also {
                    require(it.isEmpty() || (DATE_REGEX.matches(it) && runCatching { java.time.LocalDate.parse(it) }.isSuccess)) {
                        "app_guides[$pkg] verified 格式非法：$it"
                    }
                }
                AppGuide(
                    pkg, g.optString("app"),
                    stringList(g.optJSONArray("known_blockers")), stringList(g.optJSONArray("login_wall_keywords")),
                    stringList(g.optJSONArray("pre_guards")), stringList(g.optJSONArray("post_launch_guards")),
                    stringList(g.optJSONArray("readonly_rules")), stringList(g.optJSONArray("prefer_api_first")),
                    verified,
                )
            }
        }.orEmpty()

        dangerWords = stringList(safetyJson.getJSONArray("danger_words"))
        actionConfirmWords = safetyJson.optJSONArray("action_confirm_words")?.let(::stringList) ?: SafetyPolicy.DEFAULT_ACTION_CONFIRM_WORDS
        sendWords = stringList(safetyJson.getJSONArray("send_words"))
        blockedAppPrefixes = stringList(safetyJson.getJSONArray("blocked_app_prefixes"))
        sensitiveTargets = stringList(safetyJson.getJSONArray("sensitive_targets"))
    }

    fun resolvePackage(nameOrPackage: String): String = appAliases[nameOrPackage] ?: nameOrPackage
    fun matchDeeplink(uri: String): DeepLink? = deeplinks.filter { uri.startsWith(it.prefix) }.maxByOrNull { it.prefix.length }
    fun isBlockedApp(pkg: String?): Boolean = pkg != null && blockedAppPrefixes.any { pkg.startsWith(it) }
    fun findUnreliableSettingsAction(action: String): UnreliableSettingsAction? = unreliableSettingsActions.firstOrNull { it.action == action }

    fun lookupForBrain(appOrPackageOrUri: String? = null): JSONObject {
        val query = appOrPackageOrUri?.trim()?.takeIf { it.isNotEmpty() }
            ?: return JSONObject()
                .put("matched", true)
                .put("aliases", aliasesJson())
                .put("deeplinks", JSONArray(deeplinks.map { it.toJson() }))
                .put("app_guides", JSONObject().apply { appGuides.forEach { (k, v) -> put(k, v.toCompactIndexJson()) } })
                .put("app_guides_mode", "index_only")
                .put("unreliable_settings_actions", JSONArray(unreliableSettingsActions.map { it.toJson() }))

        val uriMatch = if ("://" in query) matchDeeplink(query) else null
        val settingsAction = findUnreliableSettingsAction(query)
        val resolvedPkg = when {
            uriMatch != null && uriMatch.expectPackage.isNotEmpty() -> uriMatch.expectPackage
            settingsAction != null || query.startsWith("android.settings.") -> "com.android.settings"
            else -> resolvePackage(query)
        }
        val knownPkg = resolvedPkg in appAliases.values || resolvedPkg in appGuides ||
            deeplinks.any { it.expectPackage == resolvedPkg } || isBlockedApp(resolvedPkg)
        val matched = uriMatch != null || settingsAction != null || knownPkg
        val blocked = isBlockedApp(resolvedPkg)
        val matchedDls = when {
            uriMatch != null -> listOf(uriMatch)
            matched -> deeplinks.filter { it.expectPackage == resolvedPkg }
            else -> emptyList()
        }
        val matchedSettings = when {
            settingsAction != null -> listOf(settingsAction)
            resolvedPkg == "com.android.settings" -> unreliableSettingsActions
            else -> emptyList()
        }
        return JSONObject()
            .put("matched", matched).put("query", query)
            .put("package", if (matched) resolvedPkg else JSONObject.NULL)
            .put("blocked", blocked)
            .put("deeplinks", JSONArray(matchedDls.map { it.toJson() }))
            .apply {
                if (blocked) put("blocked_reason", "目标属于敏感黑名单（blocked_app_prefixes），禁止启动或读写")
                appGuides[resolvedPkg]?.let { put("app_guide", it.toJson()) }
                if (matchedSettings.isNotEmpty()) put("unreliable_settings_actions", JSONArray(matchedSettings.map { it.toJson() }))
                if (!matched) put("available_aliases", aliasesJson())
            }
    }

    private fun aliasesJson(): JSONObject = JSONObject().apply { appAliases.forEach(::put) }

    private fun DeepLink.toJson() = JSONObject()
        .put("prefix", prefix).put("app", app).put("expect_package", expectPackage)
        .put("verified", verified).put("status", if (verified.isNotEmpty()) "verified" else "candidate_unverified")
        .put("note", note)

    private fun UnreliableSettingsAction.toJson() = JSONObject()
        .put("action", action).put("device_scope", deviceScope).put("fallback", fallback).put("verified", verified)

    private fun AppGuide.toCompactIndexJson() = JSONObject()
        .put("package", packageName).put("app", app)
        .put("verified", verified).put("status", if (verified.isNotEmpty()) "verified" else "candidate_unverified")

    private fun AppGuide.toJson() = JSONObject()
        .put("package", packageName).put("app", app)
        .put("verified", verified).put("status", if (verified.isNotEmpty()) "verified" else "candidate_unverified")
        .put("known_blockers", JSONArray(knownBlockers)).put("login_wall_keywords", JSONArray(loginWallKeywords))
        .put("pre_guards", JSONArray(preGuards)).put("post_launch_guards", JSONArray(postLaunchGuards))
        .put("readonly_rules", JSONArray(readonlyRules)).put("prefer_api_first", JSONArray(preferApiFirst))

    private companion object {
        val DATE_REGEX = Regex("^\\d{4}-\\d{2}-\\d{2}$")
        fun loadAsset(context: Context, name: String): JSONObject =
            JSONObject(context.assets.open("skillpack/$name").readBytes().decodeToString())
        fun stringMap(obj: JSONObject): Map<String, String> = obj.keys().asSequence().associateWith { obj.getString(it) }
        fun stringList(arr: JSONArray?): List<String> =
            if (arr == null) emptyList() else (0 until arr.length()).map { arr.getString(it) }
    }
}

/** 目标包出站前黑名单拦截，供 app_launch/open_uri/intent_send/share 共用。 */
internal fun ensureTargetPackageAllowed(targetPackage: String?, isBlocked: (String?) -> Boolean) {
    if (isBlocked(targetPackage)) throw GatewayError(
        ErrorCode.E_BLOCKED, "目标应用（$targetPackage）属于敏感黑名单，拒绝启动或派发",
        channel = "safety", fallback = "按站规在报告中说明目标属于敏感黑名单，不得进入",
    )
}
