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

/**
 * L2 意图通道：深链/Intent/分享。铁则（M0 发现 #1，OriginOS 深链假成功实锤）：
 * 执行后必验前台，验不上抛 E_VERIFY_FAIL，UI 导航兜底留给大脑决策。
 */
object IntentTools {

    private val ctx: Context get() = Gateway.appContext

    private val ACTION_WHITELIST = listOf(
        Intent.ACTION_VIEW, Intent.ACTION_SEND, Intent.ACTION_SENDTO, Intent.ACTION_MAIN,
    )
    private const val SETTINGS_PREFIX = "android.settings."

    fun openUri(uri: String): JSONObject {
        val hit = Gateway.skills.matchDeeplink(uri)
        ensureTargetPackageAllowed(hit?.expectPackage?.takeIf { it.isNotEmpty() }, Gateway.skills::isBlockedApp)
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(uri)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val resolvedPkg = runCatching {
            ctx.packageManager.resolveActivity(intent, 0)?.activityInfo?.packageName
        }.getOrNull()
        ensureTargetPackageAllowed(resolvedPkg, Gateway.skills::isBlockedApp)
        try {
            ctx.startActivity(intent)
        } catch (e: ActivityNotFoundException) {
            throw GatewayError(
                ErrorCode.E_NOT_FOUND, "无 app 可处理 URI：$uri",
                channel = "intent", fallback = "app_launch 目标 app 后走 UI 导航",
            )
        }
        var verified: Boolean? = null
        if (hit != null && hit.expectPackage.isNotEmpty()) {
            verified = SystemTools.waitForeground(hit.expectPackage, 3000)
            if (!verified) {
                val actual = GatewayA11yService.instance?.let { runCatching { it.foregroundPackage() }.getOrNull() }
                throw openUriVerifyFailError(hit.expectPackage, actual)
            }
        }
        return JSONObject()
            .put("opened", true)
            .put("registry_hit", hit != null)
            .put("expect_package", hit?.expectPackage ?: "")
            .put("foreground_verified", verified ?: JSONObject.NULL)
    }

    fun intentSend(action: String, uri: String?, extras: JSONObject?, pkg: String?, component: String?): JSONObject {
        return intentSend(action, uri, extras, pkg, component, null)
    }

    internal fun intentSend(
        action: String, uri: String?, extras: JSONObject?, pkg: String?, component: String?,
        observation: IntentSendObservation?,
    ): JSONObject {
        if (action !in ACTION_WHITELIST && !action.startsWith(SETTINGS_PREFIX)) throw GatewayError(
            ErrorCode.E_BLOCKED, "action「$action」不在白名单",
            fallback = "白名单：VIEW/SEND/SENDTO/MAIN/android.settings.*",
        )
        val intent = Intent(action).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        uri?.let { intent.data = Uri.parse(it) }
        extras?.keys()?.forEach { k -> intent.putExtra(k, extras.getString(k)) }
        val resolvedPackage = pkg?.let(Gateway.skills::resolvePackage)
        ensureTargetPackageAllowed(resolvedPackage, Gateway.skills::isBlockedApp)
        resolvedPackage?.let(intent::setPackage)
        var componentPackage: String? = null
        component?.let { comp ->
            // 显式组件只接受技能包注册项（防大脑幻觉组件名乱撞）
            if (comp !in Gateway.skills.shareComponents.values) throw GatewayError(
                ErrorCode.E_BLOCKED, "组件「$comp」未在技能包注册",
                fallback = "改用 package 定向 + 系统解析，或先在 apps.json 注册组件",
            )
            val p = Gateway.skills.shareComponents.entries.first { it.value == comp }.key
            ensureTargetPackageAllowed(p, Gateway.skills::isBlockedApp)
            if (resolvedPackage != null && resolvedPackage != p) throw GatewayError(
                ErrorCode.E_INVALID_ARG,
                "package「$resolvedPackage」与组件「$comp」所属包「$p」不一致",
                channel = "intent",
            )
            intent.component = ComponentName(p, comp)
            componentPackage = p
        }
        val context = ctx
        return dispatchIntentSend(
            observation,
            startActivity = {
                try {
                    context.startActivity(intent)
                } catch (e: ActivityNotFoundException) {
                    throw GatewayError(ErrorCode.E_NOT_FOUND, "Intent 无接收方：$action", channel = "intent")
                }
            },
            afterDispatch = {
                // 显式组件的包名是最终目标；不能拿可同时传入的 package 参数验证另一个 app。
                val targetPackage = componentPackage ?: resolvedPackage
                val acceptableActivities = expectedIntentLandingActivities(
                    isShareAction = action == Intent.ACTION_SEND,
                    component = component,
                    registeredShareLandingActivities = targetPackage?.let {
                        Gateway.skills.shareLandingActivities[it]
                    }.orEmpty(),
                )
                val verified = targetPackage?.let { target ->
                    SystemTools.waitForegroundLanding(target, acceptableActivities, VERIFY_TIMEOUT_MS, observation)
                }
                if (targetPackage == null) observation?.noTarget()
                val actual = if (verified == true || targetPackage == null) null
                    else GatewayA11yService.instance?.let { runCatching { it.foregroundPackage() }.getOrNull() }
                val settingsHint = Gateway.skills.findUnreliableSettingsAction(action)?.fallback
                finishIntentSend(
                    targetPackage,
                    verified,
                    acceptableActivities,
                    actualPackage = actual,
                    extraFallbackHint = settingsHint,
                )
            },
        )
    }

    fun shareText(text: String, target: String?): JSONObject = share(
        Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text), target,
    )

    fun shareFile(uri: String, mime: String, target: String?): JSONObject = share(
        Intent(Intent.ACTION_SEND).setType(mime)
            .putExtra(Intent.EXTRA_STREAM, Uri.parse(uri))
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION),
        target,
    )

    /**
     * 分享三级：技能包直达组件 → package 定向 → 系统分享面板。任务 4 的核心捷径。
     *
     * **降级只由 `startActivity` 抛异常触发，前台验不上不降级而是抛 [ErrorCode.E_VERIFY_FAIL]**
     * ——见本文件类注释那条铁则。两件事必须分开：
     * - `startActivity` 抛异常 = 这一级根本没被系统接受（组件失效、无接收方），换下一级是对的；
     * - 启动被接受但前台没起来 = **假成功**，换一级只会把同一个 app 再打一次。
     *
     * 所以验证一定要放在 `catch` **外面**：早先的写法把 `waitForeground` 和 `startActivity` 裹在
     * 同一个 `catch (e: Exception)` 里，一旦验证改成抛错就会被自己的降级分支吞掉，
     * 表现成"静默降级后报成功"，正是这条铁则要挡的形态。
     */
    private fun share(base: Intent, target: String?): JSONObject {
        base.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (target != null) {
            val pkg = Gateway.skills.resolvePackage(target)
            ensureTargetPackageAllowed(pkg, Gateway.skills::isBlockedApp)
            // 落地白名单缺省 = 回落包级（历史行为），非空则收紧到 activity 级。
            val acceptableActivities = Gateway.skills.shareLandingActivities[pkg].orEmpty()
            val direct = Gateway.skills.shareComponents[pkg]
            if (direct != null) {
                // 组件失效（如微信改版）→ 静默降级 package 定向（网关内机械回退，spec §3）
                val started = runCatching {
                    ctx.startActivity(Intent(base).setComponent(ComponentName(pkg, direct)))
                }.isSuccess
                if (started) {
                    val verified = SystemTools.waitForegroundLanding(pkg, acceptableActivities, VERIFY_TIMEOUT_MS)
                    return finishShare(ShareChannel.DIRECT_COMPONENT, pkg, verified, acceptableActivities)
                }
            }
            val started = runCatching { ctx.startActivity(Intent(base).setPackage(pkg)) }.isSuccess
            if (started) {
                val verified = SystemTools.waitForegroundLanding(pkg, acceptableActivities, VERIFY_TIMEOUT_MS)
                return finishShare(ShareChannel.PACKAGE, pkg, verified, acceptableActivities)
            }
        }
        val chooser = Intent.createChooser(base, "分享").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        try {
            ctx.startActivity(chooser)
        } catch (e: ActivityNotFoundException) {
            throw GatewayError(ErrorCode.E_NOT_FOUND, "无可分享的接收方", channel = "intent")
        }
        // 系统面板没有已知目标包，前台无从验起：如实报 null，不冒充验过。
        return finishShare(ShareChannel.CHOOSER, target ?: "", null, emptyList())
    }

    private fun finishShare(
        channel: ShareChannel,
        target: String,
        foregroundVerified: Boolean?,
        acceptableActivities: List<String> = emptyList(),
    ): JSONObject {
        val (actualPkg, actualAct) = if (channel == ShareChannel.CHOOSER) {
            null to null
        } else {
            val a11y = GatewayA11yService.instance
            val pkg = a11y?.let { runCatching { it.foregroundPackage() }.getOrNull() }
            val act = a11y?.let { runCatching { it.foregroundActivity() }.getOrNull() }
            pkg to act
        }
        return finishShareResult(
            channel = channel,
            target = target,
            foregroundVerified = foregroundVerified,
            acceptableActivities = acceptableActivities,
            actualPackage = actualPkg,
            actualActivity = actualAct,
        )
    }
}

private const val VERIFY_TIMEOUT_MS = 3000L

/** 调用内研究轨迹；只保存应用内部事实，不能用来证明系统接收或整个窗口从未落地。 */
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

    private inline fun record(body: () -> Unit) {
        try { body() } catch (_: Throwable) { available = false }
    }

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
    fun noA11y() = record {
        val at = clock()
        pollStartMs = at; pollEndMs = at; poll = "no_a11y"
    }
    fun noTarget() = record { poll = "no_target" }

    /** 固定键和值域，不记录异常正文、Intent 内容、原生身份或 UI 文本。序列化失败也不改变业务结果。 */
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

/** Release 及其他工具不求取进程身份，也不建立研究状态；准备失败只导致观测缺失。 */
internal fun createIntentSendObservation(
    debug: Boolean, toolName: String, auditId: String,
    processId: () -> Int, processInstance: () -> String, clock: () -> Long,
): IntentSendObservation? = if (debug && toolName == "intent_send") {
    runCatching { IntentSendObservation(processId(), processInstance(), auditId, clock) }.getOrNull()
} else null

/** 实际生产分派、轮询和原终态共用这条窄链；不重试、不吞业务异常。 */
internal fun dispatchIntentSend(
    observation: IntentSendObservation?, startActivity: () -> Unit, afterDispatch: () -> JSONObject,
): JSONObject {
    observation?.dispatchEntered()
    try {
        startActivity()
    } catch (error: Throwable) {
        observation?.dispatchFailed(error)
        throw error
    }
    observation?.dispatchReturned()
    return afterDispatch()
}

/** 分享三级降级用到的通道。`wireName` 是进结果 JSON 的那个值，改它等于改对外契约。 */
internal enum class ShareChannel(val wireName: String) {
    DIRECT_COMPONENT("direct_component"),
    PACKAGE("package"),
    CHOOSER("chooser"),
}

/** [resolveShareOutcome] 的结论。`verifyFailed` 为真时调用方必须抛 `E_VERIFY_FAIL`，不许报成功。 */
internal data class ShareOutcome(
    val channel: ShareChannel,
    val target: String,
    val foregroundVerified: Boolean?,
    val verifyFailed: Boolean,
)

/**
 * 分享终态判定。
 *
 * 抽成**不碰 Android 类型**的顶层纯函数，是为了能在纯 JVM 单测里覆盖：本模块单测没有
 * Robolectric，`Intent`/`Context` 一被调用就抛 "not mocked"，判据只能挂在纯逻辑上
 * （同 `resolveForeground` / `Audit.dirProvider` 的既有范式）。
 *
 * 判据只有一条，来自 `IntentTools` 类注释的铁则：**有已知目标包时，执行后前台必须验上**。
 * `foregroundVerified` 三态的语义要分清——
 * - `true`：验上了；
 * - `false`：验过且没验上 → **假成功，必须 fail-closed**；
 * - `null`：**不可验**（系统面板没有已知目标包），不是"验失败"，不得据此判失败。
 */
internal fun resolveShareOutcome(
    channel: ShareChannel,
    target: String,
    foregroundVerified: Boolean?,
): ShareOutcome = ShareOutcome(
    channel = channel,
    target = target,
    foregroundVerified = foregroundVerified,
    verifyFailed = channel != ShareChannel.CHOOSER && foregroundVerified == false,
)

/**
 * 组装 `share_text` / `share_file` 终态结果或抛出 `E_VERIFY_FAIL`。
 * 抽成不碰 Android 类型的顶层纯函数，便于在纯 JVM 单测里验证 `verification_scope`、
 * `landed_activity` 与 `com.vivo.appfilter` 拦截弹窗的错误载荷。
 */
internal fun finishShareResult(
    channel: ShareChannel,
    target: String,
    foregroundVerified: Boolean?,
    acceptableActivities: List<String> = emptyList(),
    actualPackage: String? = null,
    actualActivity: String? = null,
): JSONObject {
    val outcome = resolveShareOutcome(channel, target, foregroundVerified)
    val verificationScope: String? = when {
        channel == ShareChannel.CHOOSER -> null
        acceptableActivities.isEmpty() -> "package"
        else -> "activity"
    }
    val normalizedPkg = actualPackage?.trim()?.takeIf { it.isNotEmpty() }
    val normalizedAct = actualActivity?.trim()?.takeIf { it.isNotEmpty() }
    val driftedAfterLanding = channel != ShareChannel.CHOOSER &&
        foregroundVerified == true &&
        normalizedPkg != null &&
        normalizedPkg != outcome.target
    if (outcome.verifyFailed || driftedAfterLanding) {
        val expectedDesc = if (acceptableActivities.isEmpty()) {
            outcome.target
        } else {
            "${outcome.target}/${acceptableActivities.joinToString("|")}"
        }
        val actualSuffix = when {
            normalizedPkg != null && normalizedAct != null -> "，当前前台为 $normalizedPkg/$normalizedAct"
            normalizedPkg != null -> "，当前前台为 $normalizedPkg"
            normalizedAct != null -> "，当前前台 Activity 为 $normalizedAct"
            else -> ""
        }
        val message = "分享已发出但 ${VERIFY_TIMEOUT_MS}ms 内前台不是 $expectedDesc$actualSuffix" +
            "（${outcome.channel.wireName} 通道；OriginOS 深链假成功模式）"
        val fallback = if (normalizedPkg == "com.vivo.appfilter") {
            "前台停在系统拦截弹窗（com.vivo.appfilter），立即停下交现场用户处理弹窗，严禁绕过或重试"
        } else {
            "app_launch(${outcome.target}) 后按技能包页面地图走 UI 导航"
        }
        throw GatewayError(
            ErrorCode.E_VERIFY_FAIL,
            message,
            channel = "intent",
            retryable = false,
            fallback = fallback,
            extra = JSONObject()
                .put("expect_package", outcome.target)
                .put("actual_package", normalizedPkg ?: JSONObject.NULL)
                .put("actual_activity", normalizedAct ?: JSONObject.NULL)
                .put("verification_scope", verificationScope ?: JSONObject.NULL),
        )
    }
    return JSONObject()
        .put("shared", true)
        .put("channel", outcome.channel.wireName)
        .put("target", outcome.target)
        .put("foreground_verified", outcome.foregroundVerified ?: JSONObject.NULL)
        .put("verification_scope", verificationScope ?: JSONObject.NULL)
        .put("landed_activity", if (channel == ShareChannel.CHOOSER) JSONObject.NULL else (normalizedAct ?: JSONObject.NULL))
}

/** intent_send 分派成功后的终态：有目标但没取得正向前台证据时必须 E_VERIFY_FAIL。 */
internal data class IntentSendOutcome(
    val targetPackage: String?,
    val foregroundVerified: Boolean?,
    val verifyFailed: Boolean,
)

internal fun resolveIntentSendOutcome(
    targetPackage: String?,
    foregroundVerified: Boolean?,
): IntentSendOutcome {
    val target = targetPackage?.takeIf(String::isNotBlank)
    return IntentSendOutcome(
        targetPackage = target,
        foregroundVerified = if (target == null) null else foregroundVerified,
        verifyFailed = target != null && foregroundVerified != true,
    )
}

/**
 * 组件名只证明启动目标，不自动证明最终页面：已登记的分享落地页优先；否则要求组件本身
 * 成为前台 Activity。不能把同包的 splash 或其他页面当作组件落地。
 */
internal fun expectedIntentLandingActivities(
    isShareAction: Boolean,
    component: String?,
    registeredShareLandingActivities: List<String>,
): List<String> = when {
    isShareAction && registeredShareLandingActivities.isNotEmpty() -> registeredShareLandingActivities
    component != null -> listOf(component)
    else -> emptyList()
}

internal fun openUriVerifyFailError(
    expectPackage: String,
    actualPackage: String?,
): GatewayError {
    val normalizedActual = actualPackage?.trim()?.takeIf { it.isNotEmpty() }
    val message = if (normalizedActual != null) {
        "深链已发出但 3s 内前台不是 $expectPackage，当前前台为 $normalizedActual（OriginOS 深链假成功模式）"
    } else {
        "深链已发出但 3s 内前台不是 $expectPackage，当前前台未知（OriginOS 深链假成功模式）"
    }
    val fallback = if (normalizedActual == "com.vivo.appfilter") {
        "前台停在系统拦截弹窗（com.vivo.appfilter），立即停下交现场用户处理弹窗；或改用 app_launch($expectPackage) 后按技能包守卫走 UI 导航"
    } else {
        "app_launch($expectPackage) 后按技能包页面地图走 UI 导航"
    }
    return GatewayError(
        ErrorCode.E_VERIFY_FAIL,
        message,
        channel = "intent",
        retryable = false,
        fallback = fallback,
        extra = JSONObject()
            .put("expect_package", expectPackage)
            .put("actual_package", normalizedActual ?: JSONObject.NULL),
    )
}

/** 已分派不等于已落地；仅有正向前台证据时才允许报告已验证。 */
internal fun finishIntentSend(
    targetPackage: String?,
    foregroundVerified: Boolean?,
    acceptableActivities: List<String> = emptyList(),
    actualPackage: String? = null,
    extraFallbackHint: String? = null,
): JSONObject {
    val outcome = resolveIntentSendOutcome(targetPackage, foregroundVerified)
    val expected = if (acceptableActivities.isEmpty()) outcome.targetPackage
        else "${outcome.targetPackage}/${acceptableActivities.joinToString("|")}"
    if (outcome.verifyFailed) {
        val normalizedActual = actualPackage?.trim()?.takeIf { it.isNotEmpty() }
        val actualSuffix = if (normalizedActual != null) "，当前前台为 $normalizedActual" else ""
        val baseFallback = "只读核对当前前台与目标页面；未确认前不要重发同一 Intent"
        val fallback = listOfNotNull(
            baseFallback,
            extraFallbackHint?.trim()?.takeIf { it.isNotEmpty() },
        ).joinToString("；")
        throw GatewayError(
            ErrorCode.E_VERIFY_FAIL,
            "Intent 已分派但未能确认前台落在 $expected$actualSuffix",
            channel = "intent",
            retryable = false,
            fallback = fallback,
            extra = JSONObject()
                .put("expect_package", outcome.targetPackage ?: JSONObject.NULL)
                .put("actual_package", normalizedActual ?: JSONObject.NULL),
        )
    }
    return JSONObject()
        .put("sent", true)
        .put("target_package", outcome.targetPackage ?: JSONObject.NULL)
        .put("foreground_verified", outcome.foregroundVerified ?: JSONObject.NULL)
        .put("verification_scope", when {
            outcome.targetPackage == null -> JSONObject.NULL
            acceptableActivities.isEmpty() -> "package"
            else -> "activity"
        })
        .put("verification_status", if (outcome.foregroundVerified == true) "verified" else "dispatched_unverified")
}
