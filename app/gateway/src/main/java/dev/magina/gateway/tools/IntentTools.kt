package dev.magina.gateway.tools

import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import dev.magina.gateway.Gateway
import dev.magina.gateway.a11y.GatewayA11yService
import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.core.ensureTargetPackageAllowed
import org.json.JSONObject

/** L2 意图通道：深链/Intent/分享；执行后必验前台，验不上抛 E_VERIFY_FAIL。 */
object IntentTools {

    private val ctx: Context get() = Gateway.appContext
    private val ACTION_WHITELIST = setOf(Intent.ACTION_VIEW, Intent.ACTION_SEND, Intent.ACTION_SENDTO, Intent.ACTION_MAIN)
    private const val SETTINGS_PREFIX = "android.settings."

    fun openUri(uri: String): JSONObject {
        val hit = Gateway.skills.matchDeeplink(uri)
        ensureTargetPackageAllowed(hit?.expectPackage?.takeIf { it.isNotEmpty() }, Gateway.skills::isBlockedApp)
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(uri)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val resolvedPkg = runCatching { ctx.packageManager.resolveActivity(intent, 0)?.activityInfo?.packageName }.getOrNull()
        ensureTargetPackageAllowed(resolvedPkg, Gateway.skills::isBlockedApp)
        try {
            ctx.startActivity(intent)
        } catch (_: ActivityNotFoundException) {
            throw GatewayError(ErrorCode.E_NOT_FOUND, "无 app 可处理 URI：$uri", channel = "intent", fallback = "app_launch 目标 app 后走 UI 导航")
        }
        val verified = if (hit != null && hit.expectPackage.isNotEmpty()) {
            SystemTools.waitForeground(hit.expectPackage, VERIFY_TIMEOUT_MS).also { ok ->
                if (!ok) {
                    val actual = GatewayA11yService.instance?.let { runCatching { it.foregroundPackage() }.getOrNull() }
                    throw openUriVerifyFailError(hit.expectPackage, actual)
                }
            }
        } else null
        return JSONObject().put("opened", true).put("registry_hit", hit != null)
            .put("expect_package", hit?.expectPackage ?: "").put("foreground_verified", verified ?: JSONObject.NULL)
    }

    fun intentSend(action: String, uri: String?, extras: JSONObject?, pkg: String?, component: String?): JSONObject =
        intentSend(action, uri, extras, pkg, component, null)

    internal fun intentSend(
        action: String, uri: String?, extras: JSONObject?, pkg: String?, component: String?,
        observation: IntentSendObservation?,
    ): JSONObject {
        if (action !in ACTION_WHITELIST && !action.startsWith(SETTINGS_PREFIX)) throw GatewayError(
            ErrorCode.E_BLOCKED, "action「$action」不在白名单", fallback = "白名单：VIEW/SEND/SENDTO/MAIN/android.settings.*",
        )
        val intent = Intent(action).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        uri?.let { intent.data = Uri.parse(it) }
        extras?.keys()?.forEach { k -> intent.putExtra(k, extras.getString(k)) }
        val resolvedPkg = pkg?.let(Gateway.skills::resolvePackage)
        ensureTargetPackageAllowed(resolvedPkg, Gateway.skills::isBlockedApp)
        resolvedPkg?.let(intent::setPackage)
        val componentPkg = component?.let { comp ->
            val owner = Gateway.skills.shareComponents.entries.firstOrNull { it.value == comp }?.key
                ?: throw GatewayError(ErrorCode.E_BLOCKED, "组件「$comp」未在技能包注册", fallback = "改用 package 定向 + 系统解析，或先在 apps.json 注册组件")
            ensureTargetPackageAllowed(owner, Gateway.skills::isBlockedApp)
            if (resolvedPkg != null && resolvedPkg != owner) {
                throw GatewayError(ErrorCode.E_INVALID_ARG, "package「$resolvedPkg」与组件「$comp」所属包「$owner」不一致", channel = "intent")
            }
            intent.component = ComponentName(owner, comp)
            owner
        }
        return dispatchIntentSend(
            observation,
            startActivity = {
                try { ctx.startActivity(intent) }
                catch (_: ActivityNotFoundException) { throw GatewayError(ErrorCode.E_NOT_FOUND, "Intent 无接收方：$action", channel = "intent") }
            },
            afterDispatch = {
                val targetPkg = componentPkg ?: resolvedPkg
                val acceptable = expectedIntentLandingActivities(
                    action == Intent.ACTION_SEND, component,
                    targetPkg?.let { Gateway.skills.shareLandingActivities[it] }.orEmpty(),
                )
                val verified = targetPkg?.let { SystemTools.waitForegroundLanding(it, acceptable, VERIFY_TIMEOUT_MS, observation) }
                if (targetPkg == null) observation?.noTarget()
                val actual = if (verified == true || targetPkg == null) null
                else GatewayA11yService.instance?.let { runCatching { it.foregroundPackage() }.getOrNull() }
                finishIntentSend(targetPkg, verified, acceptable, actual, Gateway.skills.findUnreliableSettingsAction(action)?.fallback)
            },
        )
    }

    fun shareText(text: String, target: String?): JSONObject =
        share(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text), target)

    fun shareFile(uri: String, mime: String, target: String?): JSONObject = share(
        Intent(Intent.ACTION_SEND).setType(mime).putExtra(Intent.EXTRA_STREAM, Uri.parse(uri))
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION),
        target,
    )

    /** 分享三级：直达组件 → package 定向 → 系统面板；仅 startActivity 异常触发降级，前台验不上抛 E_VERIFY_FAIL。 */
    private fun share(base: Intent, target: String?): JSONObject {
        base.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (target != null) {
            val pkg = Gateway.skills.resolvePackage(target)
            ensureTargetPackageAllowed(pkg, Gateway.skills::isBlockedApp)
            val acceptable = Gateway.skills.shareLandingActivities[pkg].orEmpty()
            val direct = Gateway.skills.shareComponents[pkg]
            if (direct != null && runCatching { ctx.startActivity(Intent(base).setComponent(ComponentName(pkg, direct))) }.isSuccess) {
                return finishShare(ShareChannel.DIRECT_COMPONENT, pkg, SystemTools.waitForegroundLanding(pkg, acceptable, VERIFY_TIMEOUT_MS), acceptable)
            }
            if (runCatching { ctx.startActivity(Intent(base).setPackage(pkg)) }.isSuccess) {
                return finishShare(ShareChannel.PACKAGE, pkg, SystemTools.waitForegroundLanding(pkg, acceptable, VERIFY_TIMEOUT_MS), acceptable)
            }
        }
        try {
            ctx.startActivity(Intent.createChooser(base, "分享").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (_: ActivityNotFoundException) {
            throw GatewayError(ErrorCode.E_NOT_FOUND, "无可分享的接收方", channel = "intent")
        }
        return finishShare(ShareChannel.CHOOSER, target ?: "", null, emptyList())
    }

    private fun finishShare(
        channel: ShareChannel, target: String, foregroundVerified: Boolean?, acceptable: List<String>,
    ): JSONObject {
        val a11y = if (channel == ShareChannel.CHOOSER) null else GatewayA11yService.instance
        val pkg = a11y?.let { runCatching { it.foregroundPackage() }.getOrNull() }
        val act = a11y?.let { runCatching { it.foregroundActivity() }.getOrNull() }
        return finishShareResult(channel, target, foregroundVerified, acceptable, pkg, act)
    }
}

private const val VERIFY_TIMEOUT_MS = 3000L

/** R5 调用内观测轨迹（仅 debug + intent_send 启用，固定 12 字段 JSON）。 */
internal class IntentSendObservation(
    private val processId: Int,
    private val processInstance: String,
    private val auditId: String,
    private val clock: () -> Long,
) {
    private var available = true
    private var dispatch = "not_entered"
    private var dispatchEnteredMs: Long? = null
    private var dispatchReturnedMs: Long? = null
    private var poll = "not_entered"
    private var pollStartMs: Long? = null
    private var pollEndMs: Long? = null
    private var checks = 0

    private inline fun record(body: () -> Unit) { try { body() } catch (_: Throwable) { available = false } }
    fun dispatchEntered() = record { dispatch = "entered"; dispatchEnteredMs = clock() }
    fun dispatchReturned() = record { dispatch = "returned"; dispatchReturnedMs = clock() }
    fun dispatchFailed(error: Throwable) = record {
        dispatch = when {
            error is GatewayError && error.code == ErrorCode.E_NOT_FOUND -> "activity_not_found"
            error is SecurityException -> "security_exception"
            error is Exception -> "exception"
            else -> "error"
        }
    }
    fun pollStarted(startMs: Long) = record { poll = "incomplete"; pollStartMs = startMs }
    fun checked() = record { checks += 1 }
    fun pollFinished(reason: String) = record { pollEndMs = clock(); poll = reason }
    fun noA11y() = record { val at = clock(); pollStartMs = at; pollEndMs = at; poll = "no_a11y" }
    fun noTarget() = record { poll = "no_target" }

    fun auditNote(): String = try {
        ";r5_observation=" + JSONObject()
            .put("v", 1).put("available", available)
            .put("pid", processId).put("process_instance", processInstance).put("audit_id", auditId)
            .put("dispatch", dispatch)
            .put("dispatch_entered_ms", dispatchEnteredMs ?: JSONObject.NULL)
            .put("dispatch_returned_ms", dispatchReturnedMs ?: JSONObject.NULL)
            .put("poll", if (available) poll else "unavailable")
            .put("poll_start_ms", pollStartMs ?: JSONObject.NULL)
            .put("poll_end_ms", pollEndMs ?: JSONObject.NULL).put("checks", checks)
    } catch (_: Throwable) { ";r5_observation=unavailable" }
}

internal fun createIntentSendObservation(
    debug: Boolean, toolName: String, auditId: String,
    processId: () -> Int, processInstance: () -> String, clock: () -> Long,
): IntentSendObservation? = if (debug && toolName == "intent_send") {
    runCatching { IntentSendObservation(processId(), processInstance(), auditId, clock) }.getOrNull()
} else null

internal fun dispatchIntentSend(
    observation: IntentSendObservation?, startActivity: () -> Unit, afterDispatch: () -> JSONObject,
): JSONObject {
    observation?.dispatchEntered()
    try { startActivity() } catch (e: Throwable) { observation?.dispatchFailed(e); throw e }
    observation?.dispatchReturned()
    return afterDispatch()
}

internal enum class ShareChannel(val wireName: String) {
    DIRECT_COMPONENT("direct_component"), PACKAGE("package"), CHOOSER("chooser"),
}

internal fun expectedIntentLandingActivities(
    isShareAction: Boolean, component: String?, registeredShareLandingActivities: List<String>,
): List<String> = when {
    isShareAction && registeredShareLandingActivities.isNotEmpty() -> registeredShareLandingActivities
    component != null -> listOf(component)
    else -> emptyList()
}

internal fun finishShareResult(
    channel: ShareChannel,
    target: String,
    foregroundVerified: Boolean?,
    acceptableActivities: List<String> = emptyList(),
    actualPackage: String? = null,
    actualActivity: String? = null,
): JSONObject {
    val scope = when {
        channel == ShareChannel.CHOOSER -> null
        acceptableActivities.isEmpty() -> "package"
        else -> "activity"
    }
    val normPkg = actualPackage?.trim()?.takeIf { it.isNotEmpty() }
    val normAct = actualActivity?.trim()?.takeIf { it.isNotEmpty() }
    val verifyFailed = channel != ShareChannel.CHOOSER && foregroundVerified == false
    val drifted = channel != ShareChannel.CHOOSER && foregroundVerified == true && normPkg != null && normPkg != target
    if (verifyFailed || drifted) {
        val expectedDesc = if (acceptableActivities.isEmpty()) target else "$target/${acceptableActivities.joinToString("|")}"
        val actualSuffix = when {
            normPkg != null && normAct != null -> "，当前前台为 $normPkg/$normAct"
            normPkg != null -> "，当前前台为 $normPkg"
            normAct != null -> "，当前前台 Activity 为 $normAct"
            else -> ""
        }
        val fallback = if (normPkg == "com.vivo.appfilter") {
            "前台停在系统拦截弹窗（com.vivo.appfilter），立即停下交现场用户处理弹窗，严禁绕过或重试"
        } else "app_launch($target) 后按技能包页面地图走 UI 导航"
        throw GatewayError(
            ErrorCode.E_VERIFY_FAIL,
            "分享已发出但 ${VERIFY_TIMEOUT_MS}ms 内前台不是 $expectedDesc$actualSuffix（${channel.wireName} 通道；OriginOS 深链假成功模式）",
            channel = "intent", retryable = false, fallback = fallback,
            extra = JSONObject().put("expect_package", target).put("actual_package", normPkg ?: JSONObject.NULL)
                .put("actual_activity", normAct ?: JSONObject.NULL).put("verification_scope", scope ?: JSONObject.NULL),
        )
    }
    return JSONObject().put("shared", true).put("channel", channel.wireName).put("target", target)
        .put("foreground_verified", foregroundVerified ?: JSONObject.NULL)
        .put("verification_scope", scope ?: JSONObject.NULL)
        .put("landed_activity", if (channel == ShareChannel.CHOOSER) JSONObject.NULL else (normAct ?: JSONObject.NULL))
}

internal fun openUriVerifyFailError(expectPackage: String, actualPackage: String?): GatewayError {
    val actual = actualPackage?.trim()?.takeIf { it.isNotEmpty() }
    val actualDesc = if (actual != null) "当前前台为 $actual" else "当前前台未知"
    val fallback = if (actual == "com.vivo.appfilter") {
        "前台停在系统拦截弹窗（com.vivo.appfilter），立即停下交现场用户处理弹窗；或改用 app_launch($expectPackage) 后按技能包守卫走 UI 导航"
    } else "app_launch($expectPackage) 后按技能包页面地图走 UI 导航"
    return GatewayError(
        ErrorCode.E_VERIFY_FAIL, "深链已发出但 3s 内前台不是 $expectPackage，$actualDesc（OriginOS 深链假成功模式）",
        channel = "intent", retryable = false, fallback = fallback,
        extra = JSONObject().put("expect_package", expectPackage).put("actual_package", actual ?: JSONObject.NULL),
    )
}

internal fun finishIntentSend(
    targetPackage: String?,
    foregroundVerified: Boolean?,
    acceptableActivities: List<String> = emptyList(),
    actualPackage: String? = null,
    extraFallbackHint: String? = null,
): JSONObject {
    val target = targetPackage?.takeIf(String::isNotBlank)
    val verified = if (target == null) null else foregroundVerified
    if (target != null && verified != true) {
        val expected = if (acceptableActivities.isEmpty()) target else "$target/${acceptableActivities.joinToString("|")}"
        val actual = actualPackage?.trim()?.takeIf { it.isNotEmpty() }
        val fallback = listOfNotNull("只读核对当前前台与目标页面；未确认前不要重发同一 Intent", extraFallbackHint?.trim()?.takeIf { it.isNotEmpty() }).joinToString("；")
        throw GatewayError(
            ErrorCode.E_VERIFY_FAIL,
            "Intent 已分派但未能确认前台落在 $expected${actual?.let { "，当前前台为 $it" }.orEmpty()}",
            channel = "intent", retryable = false, fallback = fallback,
            extra = JSONObject().put("expect_package", target).put("actual_package", actual ?: JSONObject.NULL),
        )
    }
    return JSONObject().put("sent", true)
        .put("target_package", target ?: JSONObject.NULL)
        .put("foreground_verified", verified ?: JSONObject.NULL)
        .put("verification_scope", when { target == null -> JSONObject.NULL; acceptableActivities.isEmpty() -> "package"; else -> "activity" })
        .put("verification_status", if (verified == true) "verified" else "dispatched_unverified")
}
