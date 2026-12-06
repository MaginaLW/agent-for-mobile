package dev.magina.gateway.tools

import android.bluetooth.BluetoothManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import android.provider.MediaStore
import android.provider.Settings
import dev.magina.gateway.BuildConfig
import dev.magina.gateway.Gateway
import dev.magina.gateway.a11y.GatewayA11yService
import dev.magina.gateway.core.ErrorCode
import dev.magina.gateway.core.GatewayError
import dev.magina.gateway.core.ensureTargetPackageAllowed
import dev.magina.gateway.ime.EditorOriginResult
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/** L1 系统通道（无特权 API 子集）。 */
object SystemTools {

    private val ctx: Context get() = Gateway.appContext

    fun deviceInfo(): JSONObject {
        val b = (ctx.getSystemService(Context.WINDOW_SERVICE) as android.view.WindowManager).maximumWindowMetrics.bounds
        val bm = ctx.getSystemService(Context.BATTERY_SERVICE) as BatteryManager
        return JSONObject()
            .put("model", "${Build.BRAND} ${Build.MODEL}")
            .put("android", Build.VERSION.RELEASE)
            .put("sdk", Build.VERSION.SDK_INT)
            .put("screen", JSONArray(listOf(b.width(), b.height())))
            .put("density", ctx.resources.displayMetrics.density.toDouble())
            .put("battery_pct", bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY))
            .put("caps", JSONArray(Gateway.caps()))
            .put("gateway_version", BuildConfig.VERSION_NAME)
    }

    fun getState(key: String): JSONObject = when (key) {
        "bluetooth" -> {
            val adapter = (ctx.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager).adapter
                ?: throw GatewayError(ErrorCode.E_CHANNEL_DOWN, "设备无蓝牙", channel = "api")
            val on = try { adapter.isEnabled } catch (_: SecurityException) {
                throw GatewayError(ErrorCode.E_PERM_MISSING, "缺 BLUETOOTH_CONNECT 权限", channel = "api", fallback = "在网关主界面点「授予运行权限」")
            }
            state(if (on) "on" else "off", "BluetoothAdapter.isEnabled")
        }
        "wifi" -> {
            @Suppress("DEPRECATION")
            val on = (ctx.applicationContext.getSystemService(Context.WIFI_SERVICE) as android.net.wifi.WifiManager).isWifiEnabled
            state(if (on) "on" else "off", "WifiManager.isWifiEnabled")
        }
        "airplane" -> state(
            if (Settings.Global.getInt(ctx.contentResolver, Settings.Global.AIRPLANE_MODE_ON, 0) == 1) "on" else "off",
            "Settings.Global(仅此键实测可信度未标定)",
        )
        "battery" -> {
            val bm = ctx.getSystemService(Context.BATTERY_SERVICE) as BatteryManager
            JSONObject().put("value", bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY))
                .put("charging", bm.isCharging).put("source", "BatteryManager").put("cross_checked", false)
        }
        "network" -> {
            val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val nc = cm.activeNetwork?.let(cm::getNetworkCapabilities)
            val kind = when {
                nc == null -> "none"
                nc.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                nc.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
                else -> "other"
            }
            state(kind, "ConnectivityManager")
        }
        "screen" -> state(
            if ((ctx.getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive) "on" else "off",
            "PowerManager.isInteractive",
        )
        "volume" -> {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            JSONObject().put("value", am.getStreamVolume(AudioManager.STREAM_MUSIC))
                .put("max", am.getStreamMaxVolume(AudioManager.STREAM_MUSIC))
                .put("source", "AudioManager").put("cross_checked", false)
        }
        "brightness" -> state(
            Settings.System.getInt(ctx.contentResolver, Settings.System.SCREEN_BRIGHTNESS, -1).toString(),
            "Settings.System",
        )
        else -> throw GatewayError(
            ErrorCode.E_UNSUPPORTED_KEY, "key「$key」不在白名单",
            fallback = "可用：bluetooth/wifi/airplane/battery/network/screen/volume/brightness",
        )
    }

    private fun state(v: String, source: String) =
        JSONObject().put("value", v).put("source", source).put("cross_checked", false)

    fun setState(key: String, value: String): JSONObject = when (key) {
        "volume" -> {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val target = value.toIntOrNull() ?: throw GatewayError(ErrorCode.E_INVALID_ARG, "volume 需整数")
            am.setStreamVolume(AudioManager.STREAM_MUSIC, target, 0)
            val actual = am.getStreamVolume(AudioManager.STREAM_MUSIC)
            JSONObject().put("applied", true).put("verified", actual == target).put("actual", actual)
        }
        else -> throw GatewayError(
            ErrorCode.E_CHANNEL_DOWN, "system_set_state($key) 需要 Shizuku 特权通道（M1b）",
            channel = "shell", retryable = false, fallback = SYSTEM_SET_STATE_UI_FALLBACK,
        )
    }

    internal const val SYSTEM_SET_STATE_UI_FALLBACK =
        "先用 system_get_state 确认当前状态；如需 UI 兜底，调用 app_launch(\"设置\") 或 intent_send(action=\"android.settings.SETTINGS\", package=\"com.android.settings\") 打开主设置后用 ui_find/ui_action 导航（勿对 open_uri 传设置 action，OriginOS 上 BLUETOOTH_SETTINGS 子页直达不可靠）"

    fun verifyState(key: String, expected: String): JSONObject {
        val cur = getState(key)
        val actual = cur.opt("value")?.toString() ?: "null"
        return JSONObject().put("match", actual.equals(expected, ignoreCase = true))
            .put("actual", actual).put("source", cur.optString("source"))
    }

    fun foregroundApp(): JSONObject = GatewayA11yService.require().foregroundDiagnostics()

    fun keyboardState(
        probeEditorOrigin: Boolean = false,
        probeEditorBounds: Boolean = false,
        probeCursorAnchor: Boolean = false,
    ): JSONObject {
        if (listOf(probeEditorOrigin, probeEditorBounds, probeCursorAnchor).count { it } > 1) {
            throw GatewayError(ErrorCode.E_INVALID_ARG, "原点、四边与光标锚点诊断请分次查询")
        }
        val service = GatewayA11yService.require()
        val state = service.keyboardState()
        if (probeCursorAnchor) return readCursorAnchor(service, state)
        if (probeEditorBounds) return state.put("ime_editor_bounds", JSONObject.NULL).put("ime_editor_bounds_reason", "unsupported")
        if (probeEditorOrigin) return state.put("ime_editor_origin", JSONObject.NULL).put("ime_editor_origin_reason", "unsupported")
        return state
    }

    // 暂留供 Wave-1 未改动 ime/EditorOriginDiagnosticTest 编译兼容；Wave-2 随 ToolCatalog/GatewayIme 同步移除。
    internal fun finishEditorOriginRead(
        state: JSONObject, request: CompletableFuture<EditorOriginResult>, sessionId: String, stillCurrent: () -> Boolean,
    ): JSONObject {
        fun noOrigin(r: EditorOriginResult.Unavailable) =
            state.put("ime_editor_origin", JSONObject.NULL).put("ime_editor_origin_reason", r.name.lowercase())
        val result = try { request.get(2, TimeUnit.SECONDS) }
        catch (_: TimeoutException) { request.cancel(false); EditorOriginResult.Unavailable.TIMEOUT }
        catch (_: ExecutionException) { EditorOriginResult.Unavailable.REQUEST_FAILED }
        return when (result) {
            is EditorOriginResult.Unavailable -> noOrigin(result)
            is EditorOriginResult.Available -> if (!stillCurrent()) noOrigin(EditorOriginResult.Unavailable.CONTEXT_CHANGED)
            else state.put("ime_editor_origin", JSONObject().put("session_id", sessionId).put("x", result.point.x.toDouble()).put("y", result.point.y.toDouble()))
        }
    }

    fun appLaunch(nameOrPackage: String): JSONObject {
        val pkg = Gateway.skills.resolvePackage(nameOrPackage)
        ensureTargetPackageAllowed(pkg, Gateway.skills::isBlockedApp)
        val intent = ctx.packageManager.getLaunchIntentForPackage(pkg)
            ?: throw GatewayError(ErrorCode.E_NOT_FOUND, "找不到可启动的 app：$pkg", channel = "intent", fallback = "确认包名或在技能包 apps.json 加别名")
        ctx.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        val verified = waitForeground(pkg, 3000)
        val actual = if (verified) pkg else GatewayA11yService.instance?.let { runCatching { it.foregroundPackage() }.getOrNull() }
        return buildAppLaunchResult(pkg, verified, actual)
    }

    internal fun buildAppLaunchResult(pkg: String, verified: Boolean, actualPackage: String?): JSONObject {
        val actual = actualPackage?.trim()?.takeIf { it.isNotEmpty() }
        return JSONObject().put("launched", true).put("package", pkg)
            .put("foreground_verified", verified).put("actual_package", actual ?: JSONObject.NULL)
            .apply {
                if (!verified && actual != null) put(
                    "hint",
                    if (actual == "com.vivo.appfilter") "当前前台停在系统拦截弹窗（$actual），请立即停止并交现场用户处理"
                    else "3s 内前台停在 $actual，未切到 $pkg；请先核对当前前台状态",
                )
            }
    }

    fun clipboard(op: String, text: String?): JSONObject {
        val cm = ctx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        return when (op) {
            "set" -> { cm.setPrimaryClip(ClipData.newPlainText("gateway", text ?: "")); JSONObject().put("done", true) }
            "get" -> {
                val clip = try { cm.primaryClip } catch (_: SecurityException) { null }
                val value = clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(ctx)?.toString()
                    ?: throw GatewayError(ErrorCode.E_PERM_MISSING, "剪贴板读取被系统限制", channel = "api", fallback = "把「执行网关」设为默认输入法后重试（IME 豁免）")
                JSONObject().put("text", value)
            }
            else -> throw GatewayError(ErrorCode.E_INVALID_ARG, "op ∈ get|set")
        }
    }

    fun mediaQuery(type: String, album: String?, limit: Int): JSONObject {
        if (type != "image" && type != "screenshot") throw GatewayError(ErrorCode.E_INVALID_ARG, "type ∈ image|screenshot（video 待需求）")
        if (ctx.checkSelfPermission(android.Manifest.permission.READ_MEDIA_IMAGES) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            throw GatewayError(
                ErrorCode.E_PERM_MISSING, "缺 READ_MEDIA_IMAGES（重装后可能被系统重置）", channel = "api",
                fallback = "网关主界面点「授予运行权限」；或 adb shell pm grant dev.magina.gateway android.permission.READ_MEDIA_IMAGES",
            )
        }
        val proj = arrayOf(
            MediaStore.Images.Media._ID, MediaStore.Images.Media.DISPLAY_NAME,
            MediaStore.Images.Media.DATE_ADDED, MediaStore.Images.Media.SIZE, MediaStore.Images.Media.BUCKET_DISPLAY_NAME,
        )
        val (sel, selArgs) = when {
            type == "screenshot" -> "${MediaStore.Images.Media.BUCKET_DISPLAY_NAME} IN (?,?,?) OR ${MediaStore.Images.Media.RELATIVE_PATH} LIKE ?" to
                arrayOf("Screenshots", "截屏", "截图", "%Screenshots%")
            album != null -> "${MediaStore.Images.Media.BUCKET_DISPLAY_NAME} = ?" to arrayOf(album)
            else -> null to null
        }
        val items = JSONArray()
        try {
            ctx.contentResolver.query(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, proj, sel, selArgs, "${MediaStore.Images.Media.DATE_ADDED} DESC")?.use { c ->
                while (c.moveToNext() && items.length() < limit) {
                    items.put(JSONObject()
                        .put("uri", "${MediaStore.Images.Media.EXTERNAL_CONTENT_URI}/${c.getLong(0)}")
                        .put("name", c.getString(1)).put("date_added", c.getLong(2))
                        .put("size", c.getLong(3)).put("album", c.getString(4) ?: ""))
                }
            }
        } catch (_: SecurityException) {
            throw GatewayError(ErrorCode.E_PERM_MISSING, "缺媒体读取权限", channel = "api", fallback = "在网关主界面点「授予运行权限」")
        }
        if (items.length() == 0) throw GatewayError(
            ErrorCode.E_NOT_FOUND, "media_query 无结果（type=$type album=$album）",
            channel = "api", fallback = "type=image 不带 album 重查，或改走相册 app UI 路径",
        )
        return JSONObject().put("items", items)
    }

    fun waitForeground(pkg: String, timeoutMs: Long): Boolean = waitForegroundLanding(pkg, emptyList(), timeoutMs)

    fun waitForegroundLanding(pkg: String, acceptableActivities: List<String>, timeoutMs: Long): Boolean =
        waitForegroundLanding(pkg, acceptableActivities, timeoutMs, null)

    internal fun waitForegroundLanding(
        pkg: String, acceptableActivities: List<String>, timeoutMs: Long, observation: IntentSendObservation?,
    ): Boolean = pollForegroundLanding(
        timeoutMs = timeoutMs,
        matches = GatewayA11yService.instance?.let { s ->
            { isAcceptableLanding(s.foregroundPackage(), s.foregroundActivity(), pkg, acceptableActivities) }
        },
        clock = SystemClock::elapsedRealtime,
        sleep = SystemClock::sleep,
        observation = observation,
    )
}

internal fun pollForegroundLanding(
    timeoutMs: Long,
    matches: (() -> Boolean)?,
    clock: () -> Long,
    sleep: (Long) -> Unit,
    observation: IntentSendObservation? = null,
): Boolean {
    if (matches == null) { observation?.noA11y(); return false }
    val start = clock()
    observation?.pollStarted(start)
    try {
        while (clock() - start < timeoutMs) {
            val hit = matches()
            observation?.checked()
            if (hit) { observation?.pollFinished("hit"); return true }
            sleep(200)
        }
        observation?.pollFinished("timeout")
        return false
    } catch (error: Throwable) {
        observation?.pollFinished("interrupted")
        throw error
    }
}

internal fun isAcceptableLanding(
    foregroundPackage: String,
    foregroundActivity: String,
    expectedPackage: String,
    acceptableActivities: List<String>,
): Boolean = foregroundPackage == expectedPackage &&
    (acceptableActivities.isEmpty() || (foregroundActivity.isNotEmpty() && acceptableActivities.any { it == foregroundActivity }))
