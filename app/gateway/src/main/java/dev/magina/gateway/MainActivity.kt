package dev.magina.gateway

import android.Manifest
import android.app.Activity
import android.content.*
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import android.view.View
import android.widget.*
import android.widget.LinearLayout.LayoutParams
import dev.magina.gateway.a11y.GatewayA11yService
import dev.magina.gateway.core.AuditFilter
import dev.magina.gateway.core.AuditLogReader
import dev.magina.gateway.mcp.McpServer
import dev.magina.gateway.notification.GatewayNotificationListenerService
import dev.magina.gateway.ui.GatewayDashboardModel
import dev.magina.gateway.ui.GatewayHealthSnapshot
import dev.magina.gateway.ui.PermissionCheckItem
import java.util.concurrent.Executors

/** 设备端执行网关 4-Tab 只读控制台（状态 / 宏目录 / 技能包 / 审计）。 */
class MainActivity : Activity() {
    private enum class Tab(val label: String) { STATUS("状态"), MACROS("宏目录"), SKILLS("技能包"), AUDIT("审计") }

    private var activeTab = Tab.STATUS; private var tokenVisible = false; private var auditFilter = AuditFilter.ALL
    private var selectedAuditDay: String? = null; private var availableAuditDays: List<String> = emptyList(); private var auditGeneration = 0
    private lateinit var headerView: TextView; private lateinit var statusSummaryView: TextView
    private lateinit var tokenValueView: TextView; private lateinit var tokenToggleButton: Button
    private lateinit var macroSummaryView: TextView; private lateinit var macroListContainer: LinearLayout
    private lateinit var skillPackView: TextView; private lateinit var auditDayButton: Button
    private lateinit var auditStatusStripView: TextView; private lateinit var auditContentView: TextView
    private val tabButtons = LinkedHashMap<Tab, Button>(); private val tabContainers = LinkedHashMap<Tab, LinearLayout>()
    private val auditFilterButtons = LinkedHashMap<AuditFilter, Button>()
    private val auditExecutor = Executors.newSingleThreadExecutor()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Gateway.init(this)
        val root = col("#F5F6F8", 32, 48, 32, 32)
        headerView = tv("手机 Agent 执行网关  v${BuildConfig.VERSION_NAME}", 18f, "#1A1C1E", true).apply { setPadding(4, 0, 4, 16) }
        root.addView(headerView)
        val tabBar = row(16)
        Tab.values().forEach { tab -> btn(tab.label, 13f) { switchTab(tab) }.also { tabButtons[tab] = it; tabBar.addView(it, weightLp()) } }
        root.addView(tabBar)
        val content = col().apply {
            addView(buildStatusTab().also { tabContainers[Tab.STATUS] = it })
            addView(buildMacrosTab().also { tabContainers[Tab.MACROS] = it })
            addView(buildSkillsTab().also { tabContainers[Tab.SKILLS] = it })
            addView(buildAuditTab().also { tabContainers[Tab.AUDIT] = it })
        }
        root.addView(ScrollView(this).apply { addView(content) }, LayoutParams(LayoutParams.MATCH_PARENT, 0, 1f))
        setContentView(root)
        switchTab(Tab.STATUS)
    }

    override fun onResume() { super.onResume(); refreshStatus(); if (activeTab != Tab.STATUS) refreshTab(activeTab) }
    override fun onPause() { if (tokenVisible) { tokenVisible = false; updateTokenDisplay() }; super.onPause() }
    override fun onDestroy() { auditExecutor.shutdownNow(); super.onDestroy() }

    private fun buildStatusTab() = cardContainer().apply {
        statusSummaryView = monoTv().apply { setPadding(0, 0, 0, 24) }; addView(statusSummaryView)
        val tokenBox = col().apply {
            background = cardBg("#EEF2F6"); setPadding(24, 20, 24, 20)
            tokenValueView = monoTv("#1A1C1E").apply { setPadding(0, 0, 0, 12) }; addView(tokenValueView)
            tokenToggleButton = btn("显示 token") { tokenVisible = !tokenVisible; updateTokenDisplay() }
            val copyBtn = btn("复制 token") {
                (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText("gateway-token", Gateway.token()))
                Toast.makeText(this@MainActivity, "token 已复制", Toast.LENGTH_SHORT).show()
            }
            addView(row().apply { addView(tokenToggleButton, weightLp()); addView(copyBtn, weightLp()) })
        }
        addView(tokenBox)
        listOf<Pair<String, () -> Unit>>(
            "① 授予运行权限（蓝牙/通知/媒体）" to ::requestRuntimePermissions,
            "② 开启无障碍服务" to { openSettingsScreen(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) },
            "③ 启用网关输入法" to { openSettingsScreen(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS)) },
            "④ 授予悬浮窗（确认层）" to { openSettingsScreen(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName"))) },
            "⑤ 电池优化 / 后台保活设置" to ::openBatteryOptimizationSettings,
            "⑥ 启动网关（开机自动恢复）" to { serviceAction(true) },
            "开启通知使用权（L3 只读通道）" to { openSettingsScreen(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)) },
            "停止网关（同时关闭开机恢复）" to { serviceAction(false) },
            "刷新状态" to ::refreshStatus,
        ).forEach { (l, a) -> addView(btn(l, onClick = a)) }
    }

    private fun buildMacrosTab() = cardContainer().apply {
        macroSummaryView = tv("", 13f, "#374151").apply { setPadding(0, 0, 0, 16) }
        macroListContainer = col(); addView(macroSummaryView); addView(macroListContainer)
    }

    private fun buildSkillsTab() = cardContainer().apply { skillPackView = monoTv(); addView(skillPackView) }

    private fun buildAuditTab() = cardContainer().apply {
        auditStatusStripView = tv("当日暂无审计记录", 13f, "#0F172A", true).apply { background = cardBg("#E0F2FE"); setPadding(24, 18, 24, 18) }
        addView(auditStatusStripView, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { setMargins(0, 0, 0, 12) })
        val fRow = row(8)
        AuditFilter.values().forEach { f -> btn(f.label, 12f) { auditFilter = f; refreshAuditTab() }.also { auditFilterButtons[f] = it; fRow.addView(it, weightLp()) } }
        addView(fRow)
        auditDayButton = btn("切换日期") {
            if (availableAuditDays.size > 1) {
                val i = availableAuditDays.indexOf(selectedAuditDay)
                selectedAuditDay = availableAuditDays[if (i < 0) 0 else (i + 1) % availableAuditDays.size]
                refreshAuditTab()
            } else Toast.makeText(this@MainActivity, "当前仅有 1 天审计记录", Toast.LENGTH_SHORT).show()
        }
        addView(row(12).apply { addView(auditDayButton, weightLp()); addView(btn("刷新审计") { refreshAuditTab() }, weightLp()) })
        auditContentView = monoTv(); addView(auditContentView)
    }

    private fun switchTab(target: Tab) {
        activeTab = target
        Tab.values().forEach { t -> tabContainers[t]?.visibility = if (t == target) View.VISIBLE else View.GONE; tabButtons[t]?.setSelectedStyle(t == target) }
        refreshTab(target)
    }

    private fun refreshTab(t: Tab) = when (t) {
        Tab.STATUS -> refreshStatus(); Tab.MACROS -> refreshMacrosTab()
        Tab.SKILLS -> { skillPackView.text = GatewayDashboardModel.buildSkillPackOverview(Gateway.skills) }
        Tab.AUDIT -> refreshAuditTab()
    }

    private fun refreshStatus() {
        val diag = GatewayA11yService.instance?.let { runCatching { it.foregroundDiagnostics() }.getOrNull() }
        val fg = when {
            GatewayA11yService.instance == null -> "无障碍未连接"; diag == null -> "诊断暂不可用"
            diag.optBoolean("foreground_known", false) -> "${diag.optString("package")} / ${diag.optString("activity").ifBlank { "(bootstrap)" }}"
            else -> "未知（${diag.optString("foreground_reason", "unknown")}）"
        }
        val topo = diag?.optString("window_topology", "unknown")?.ifBlank { "unknown" } ?: "a11y_disconnected"
        val batt = runCatching { (getSystemService(Context.POWER_SERVICE) as PowerManager).isIgnoringBatteryOptimizations(packageName) }.getOrDefault(false)
        val boot = when { GatewayService.bootChoiceSaveUnconfirmed -> "UNKNOWN（选择保存未确认）"; GatewayService.resumeAfterBoot(this) -> "已开启"; else -> "未开启" }
        statusSummaryView.text = GatewayDashboardModel.formatHealthSummary(
            GatewayHealthSnapshot(BuildConfig.VERSION_NAME, Gateway.DEFAULT_PORT, McpServer.running, boot, Gateway.caps(), Gateway.audit.writeFailures, fg, topo, batt, collectPermissions(batt)),
        )
        updateTokenDisplay()
    }

    private fun updateTokenDisplay() {
        val raw = Gateway.token()
        tokenValueView.text = "Token：${if (tokenVisible) raw else GatewayDashboardModel.maskToken(raw)}"
        tokenToggleButton.text = if (tokenVisible) "隐藏 token" else "显示 token"
    }

    private fun refreshMacrosTab() {
        val cards = GatewayDashboardModel.buildMacroCards(Gateway.macros.all())
        val verified = cards.count { it.isVerified }
        macroSummaryView.text = "共 ${cards.size} 枚内置声明式宏（已转正 $verified / 候选 ${cards.size - verified}）。\n本页仅只读展示；宏仅可经 MCP skill_macro_exec 调用并受统一安全门与确认卡约束。"
        macroListContainer.removeAllViews()
        cards.forEach { c ->
            val block = col().apply {
                background = cardBg(if (c.isVerified) "#ECFDF5" else "#F3F4F6"); setPadding(24, 18, 24, 18)
                addView(tv("${c.id}  [${if (c.isVerified) "✅ 已转正 ${c.verified}" else "🧪 候选未实测"}]", 14f, if (c.isVerified) "#065F46" else "#374151", true))
                addView(monoTv(size = 12f).apply {
                    text = "应用：${c.app}（${c.expectPackage}） | ${if (c.readonly) "只读" else "读写"}\n用途：${c.description}\n参数：${c.paramsSummary}\n步骤（${c.stepCount}）：${c.stepToolsFlow}"
                    setPadding(0, 8, 0, 0)
                })
            }
            macroListContainer.addView(block, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { setMargins(0, 0, 0, 14) })
        }
    }

    private fun refreshAuditTab() {
        AuditFilter.values().forEach { auditFilterButtons[it]?.setSelectedStyle(it == auditFilter) }
        val gen = ++auditGeneration; val day = selectedAuditDay; val filter = auditFilter; val dir = Gateway.audit.auditDirectory()
        auditContentView.text = "正在读取审计日志…"
        auditExecutor.execute {
            val page = AuditLogReader.readDay(dir, day, filter)
            val rendered = GatewayDashboardModel.formatAuditPage(page, filter)
            runOnUiThread {
                if (isFinishing || isDestroyed || gen != auditGeneration) return@runOnUiThread
                availableAuditDays = page.availableDays; selectedAuditDay = page.dayKey
                auditDayButton.text = page.dayKey?.let { "日期：$it" } ?: "切换日期"
                auditStatusStripView.text = GatewayDashboardModel.formatAuditStatusStrip(page)
                auditContentView.text = rendered
            }
        }
    }

    private fun collectPermissions(batteryIgnored: Boolean): List<PermissionCheckItem> {
        fun granted(p: String) = checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED
        val btOk = Build.VERSION.SDK_INT < Build.VERSION_CODES.S || granted(Manifest.permission.BLUETOOTH_CONNECT)
        val notifOk = Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU || granted(Manifest.permission.POST_NOTIFICATIONS)
        val mediaOk = granted(if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) Manifest.permission.READ_MEDIA_IMAGES else Manifest.permission.READ_EXTERNAL_STORAGE)
        val nlHint = if (GatewayNotificationListenerService.isAccessGranted(this)) "已授权但监听服务尚未连接；若刚开启可稍候或重新开关通知使用权" else "点「开启通知使用权（L3 只读通道）」按需授权"
        return listOf(
            PermissionCheckItem("a11y", "无障碍服务（GatewayA11yService）", GatewayA11yService.instance != null, true, "点「开启无障碍服务」启用执行网关"),
            PermissionCheckItem("overlay", "悬浮窗权限（ConfirmOverlay）", Settings.canDrawOverlays(this), true, "点「授予悬浮窗」以允许危险动作确认卡"),
            PermissionCheckItem("ime", "网关输入法（GatewayIme）", Gateway.imeEnabled(), true, "点「启用网关输入法」以启用中文注入通道"),
            PermissionCheckItem("notifications", "通知权限（前台服务与审批提醒）", notifOk, false, "点「授予运行权限」允许弹窗通知"),
            PermissionCheckItem("bluetooth", "蓝牙读取权限（BLUETOOTH_CONNECT）", btOk, false, "点「授予运行权限」后才可读取蓝牙状态"),
            PermissionCheckItem("media", "媒体读取权限（media_query）", mediaOk, false, "点「授予运行权限」后可查截图与相册"),
            PermissionCheckItem("battery", "忽略电池优化（后台保活）", batteryIgnored, false, "点「电池优化 / 后台保活设置」放行执行网关"),
            PermissionCheckItem("notif_listener", "通知读取通道（L3 只读，可选）", GatewayNotificationListenerService.isConnectedAndGranted(this), false, nlHint),
        )
    }

    private fun requestRuntimePermissions() {
        val perms = buildList {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) add(Manifest.permission.BLUETOOTH_CONNECT)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) { add(Manifest.permission.POST_NOTIFICATIONS); add(Manifest.permission.READ_MEDIA_IMAGES) }
            else add(Manifest.permission.READ_EXTERNAL_STORAGE)
        }
        if (perms.isNotEmpty()) requestPermissions(perms.toTypedArray(), 1)
    }

    private fun openBatteryOptimizationSettings() {
        try { startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)) } catch (_: ActivityNotFoundException) {
            openSettingsScreen(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
        }
    }

    private fun openSettingsScreen(intent: Intent) {
        try { startActivity(intent) } catch (e: ActivityNotFoundException) {
            Log.w("GatewayUi", "无法打开设置页: ${intent.action}", e)
            Toast.makeText(this, "设备未提供对应设置入口，请在系统设置手动查找", Toast.LENGTH_LONG).show()
        }
    }

    private fun serviceAction(start: Boolean) {
        try { if (start) GatewayService.start(this) else GatewayService.stop(this) } catch (e: RuntimeException) {
            Log.w("GatewayUi", "用户切换网关服务失败", e)
            Toast.makeText(this, if (GatewayService.bootChoiceSaveUnconfirmed) "操作未完整完成；开机恢复选择保存未确认，请检查状态" else "系统未完成服务操作，请检查状态", Toast.LENGTH_LONG).show()
        }
        headerView.postDelayed({ if (!isFinishing && !isDestroyed) refreshStatus() }, 500)
    }

    private fun Button.setSelectedStyle(sel: Boolean) { setTypeface(null, if (sel) Typeface.BOLD else Typeface.NORMAL); alpha = if (sel) 1f else 0.7f }
    private fun col(bg: String? = null, l: Int = 0, t: Int = 0, r: Int = 0, b: Int = 0) = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL; bg?.let { setBackgroundColor(Color.parseColor(it)) }
        if (l != 0 || t != 0 || r != 0 || b != 0) setPadding(l, t, r, b)
    }
    private fun row(bottomPad: Int = 0) = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; if (bottomPad != 0) setPadding(0, 0, 0, bottomPad) }
    private fun cardContainer() = col().apply { background = cardBg("#FFFFFF"); setPadding(28, 28, 28, 28) }
    private fun cardBg(hex: String) = GradientDrawable().apply { setColor(Color.parseColor(hex)); cornerRadius = 16f }
    private fun weightLp() = LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f)
    private fun tv(text: String, size: Float, color: String, bold: Boolean = false) = TextView(this).apply {
        this.text = text; textSize = size; setTextColor(Color.parseColor(color)); if (bold) setTypeface(typeface, Typeface.BOLD)
    }
    private fun monoTv(color: String = "#1F2937", size: Float = 13f) = TextView(this).apply {
        textSize = size; typeface = Typeface.MONOSPACE; setTextColor(Color.parseColor(color))
    }
    private fun btn(label: String, size: Float? = null, onClick: () -> Unit) = Button(this).apply {
        text = label; size?.let { textSize = it }; setOnClickListener { onClick() }
    }
}
