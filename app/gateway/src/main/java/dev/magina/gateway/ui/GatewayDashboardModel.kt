package dev.magina.gateway.ui

import dev.magina.gateway.core.AuditFilter
import dev.magina.gateway.core.AuditPage
import dev.magina.gateway.core.SkillPack
import dev.magina.gateway.macro.MacroSpec
import java.util.Locale

data class PermissionCheckItem(
    val key: String,
    val label: String,
    val granted: Boolean,
    val requiredForCore: Boolean,
    val guidance: String,
)

data class GatewayHealthSnapshot(
    val versionName: String,
    val port: Int,
    val serverRunning: Boolean,
    val bootRestoreState: String,
    val capabilities: List<String>,
    val auditWriteFailures: Long,
    val foregroundSummary: String,
    val windowTopology: String,
    val batteryOptimizationIgnored: Boolean,
    val permissions: List<PermissionCheckItem>,
)

internal data class MacroCardModel(
    val id: String,
    val app: String,
    val expectPackage: String,
    val description: String,
    val readonly: Boolean,
    val verified: String,
    val isVerified: Boolean,
    val paramsSummary: String,
    val stepCount: Int,
    val stepToolsFlow: String,
)

/** 网关设备端 4-Tab 面板的纯 Kotlin 脱敏格式化器。 */
object GatewayDashboardModel {

    fun maskToken(token: String): String = token.trim().let {
        if (it.length < 8) "••••••••" else "${it.take(4)}••••••••${it.takeLast(4)}"
    }

    fun formatPermissionLine(item: PermissionCheckItem): String = if (item.granted) "✅ ${item.label}"
    else "⚠ ${item.label}（${if (item.requiredForCore) "必需缺失" else "可选缺失"}）：${item.guidance}"

    fun formatHealthSummary(s: GatewayHealthSnapshot): String = buildString {
        appendLine("== 执行网关 ${s.versionName} ==")
        appendLine("MCP 端点：http://127.0.0.1:${s.port}/mcp")
        appendLine("服务状态：${if (s.serverRunning) "运行中 ✅" else "未启动"}")
        appendLine("开机恢复：${s.bootRestoreState}")
        appendLine("能力位：${s.capabilities.joinToString(", ").ifEmpty { "无" }}")
        appendLine("前台诊断：${s.foregroundSummary}")
        appendLine("窗口拓扑：${s.windowTopology}")
        appendLine("电池白名单：${if (s.batteryOptimizationIgnored) "已忽略电池优化 ✅" else "未配置（建议加白名单保活）"}")
        appendLine(
            if (s.auditWriteFailures > 0) "⚠ 审计写盘告警：累计失败 ${s.auditWriteFailures} 次，请检查存储状态"
            else "审计证据链：正常（writeFailures=0）",
        )
        val missingCore = s.permissions.count { it.requiredForCore && !it.granted }
        val missingAny = s.permissions.count { !it.granted }
        appendLine("\n== 权限与通道自检（缺失核心 $missingCore 项 / 总缺失 $missingAny 项）==")
        s.permissions.forEach { appendLine(formatPermissionLine(it)) }
        appendLine("\n== PC 侧接入 ==")
        appendLine("adb forward tcp:${s.port} tcp:${s.port}")
        append("在 PC 仓库通过 scripts/dispatch.ps1（Codex + gateway）派单")
    }

    internal fun buildMacroCards(macros: List<MacroSpec>): List<MacroCardModel> = macros
        .sortedWith(compareByDescending<MacroSpec> { it.verified.isNotEmpty() }.thenBy { it.id })
        .map { spec ->
            val paramsSummary = if (spec.params.isEmpty()) "无参数" else spec.params.values.joinToString("；") { p ->
                "${p.name}(${if (p.required) "必填" else "可选"}, ${p.minLength}..${p.maxLength}字)"
            }
            MacroCardModel(
                spec.id, spec.app, spec.expectPackage, spec.description, spec.readonly,
                spec.verified, spec.verified.isNotEmpty(), paramsSummary,
                spec.steps.size, spec.steps.joinToString(" → ") { it.tool },
            )
        }

    fun buildSkillPackOverview(skills: SkillPack): String = buildString {
        val verifiedDls = skills.deeplinks.count { it.verified.isNotEmpty() }
        appendLine("== 内置技能包与安全守卫（只读）==")
        appendLine("App 别名：${skills.appAliases.size} 个 | 指南：${skills.appGuides.size} 个")
        appendLine("深链注册：${skills.deeplinks.size} 条（✅ 已实测 $verifiedDls / 🔵 候选 ${skills.deeplinks.size - verifiedDls}）")
        appendLine("黑名单前缀：${skills.blockedAppPrefixes.size} 个 | 敏感目标：${skills.sensitiveTargets.size} 个")
        appendLine("词表规模：不可逆 ${skills.dangerWords.size} / 泛化确认 ${skills.actionConfirmWords.size} / 可撤回发送 ${skills.sendWords.size}")
        appendLine("\n【已登记 App 别名】")
        skills.appAliases.entries.sortedBy { it.key }.forEach { (a, pkg) ->
            appendLine("• $a → $pkg${if (pkg in skills.appGuides) " [含守卫]" else ""}")
        }
        appendLine("\n【深链注册表】")
        skills.deeplinks.forEach { dl ->
            val mark = if (dl.verified.isNotEmpty()) "✅ ${dl.verified}" else "🔵 未实测"
            appendLine("• ${dl.prefix} → ${dl.app}（${dl.expectPackage}）[$mark]")
        }
        if (skills.unreliableSettingsActions.isNotEmpty()) {
            appendLine("\n【不可靠系统设置 Action】")
            skills.unreliableSettingsActions.forEach { appendLine("• ${it.action}（${it.deviceScope}）：${it.fallback}") }
        }
        appendLine("\n【敏感黑名单前缀（人工确认不可绕过）】")
        appendLine(skills.blockedAppPrefixes.joinToString("、").ifEmpty { "无" })
    }

    fun formatAuditStatusStrip(page: AuditPage): String {
        val s = page.summary
        if (page.dayKey == null || s == null || s.totalCount <= 0) return "当日暂无审计记录"
        val rate = String.format(Locale.US, "%.1f%%", s.okCount * 100.0 / s.totalCount)
        val failSuffix = s.topFailureCode?.takeIf { it.isNotBlank() && s.failureCount > 0 }?.let { "（主要：$it）" }.orEmpty()
        return "当日(${s.dayKey})：总 ${s.totalCount} | 成功率 $rate | 宏 ${s.macroExecCount}/子步 ${s.macroCount} | 安全 ${s.safetyCount} | 失败 ${s.failureCount}$failSuffix"
    }

    fun formatAuditPage(page: AuditPage, filter: AuditFilter): String = buildString {
        appendLine("== 审计日志回放（只读 · 筛选：${filter.label}）==")
        val s = page.summary
        if (page.dayKey == null || s == null) {
            append("本地尚无审计 jsonl 记录。派单或调用 MCP 工具后会自动落盘于 filesDir/audit/YYYYMMDD.jsonl。")
            return@buildString
        }
        appendLine("日期：${page.dayKey}（共 ${page.availableDays.size} 天记录）")
        appendLine("当日汇总：总 ${s.totalCount} | OK ${s.okCount} | 失败 ${s.failureCount} | 安全 ${s.safetyCount} | 宏子步 ${s.macroCount}")
        if (s.malformedLines > 0) appendLine("⚠ 已容错跳过损坏行：${s.malformedLines} 行")
        if (page.records.isEmpty()) {
            append("\n当前筛选「${filter.label}」下无匹配记录。")
            return@buildString
        }
        appendLine("\n显示最近 ${page.records.size} 条（新 → 旧）：")
        page.records.forEach { r ->
            appendLine("\n${r.id} [${r.timestamp.substringAfter('T', r.timestamp)}] ${r.tool} → ${r.result} (${r.elapsedMs}ms, ${r.channel.ifBlank { "-" }})")
            if (r.argsSummary.isNotBlank()) appendLine("  参数：${r.argsSummary}")
            if (r.note.isNotBlank()) appendLine("  备注：${r.note}")
        }
    }
}
