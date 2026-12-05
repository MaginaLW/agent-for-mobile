# 待办与有效决定

> 当前状态见 [STATUS](../STATUS.md)。本文只放待办和仍有效的决定；过程记录不进本文。
> 2026-11-15 精简前的全文用 `git show e1bae37:docs/backlog.md` 查看。

## 1. 下一轮任务安排

### 阶段 7A 与阶段 7B 选项 II（2026-12-05 离线完成，待 PA2553 真机验收）

- **阶段 7A 已离线落地**：
  - `scripts/run-daily-readonly.ps1`：`shopping` 套餐收紧为 `@('taobao')`（保留 `jd` 于白名单注册表）；新增 `.checks/daily-readonly.lock` 批级独占锁（`FileShare::None` 句柄判活、独立 `try/catch` 释放、`-DryRun` 不建锁）、`-ManageGatewayLifecycle`（冷/热态判定、前置预热失败标 `not_executed` 终止、`finally` 仅停自启 `GatewayService`）、严格模式安全的 `ConvertFrom-DailyBootstrapResult`，以及 `BatchId`/`GatewayLifecycle`/`未执行` 计数（`run-daily-readonly-offline.ps1` `15 passed`）。
  - `scripts/tasks/bili-readonly-browse.md` 默认首步宏切换为 `bili_readonly_feed_prepare`（保留 `bili_readonly_prepare` 兜底说明）。
  - `scripts/report-ledger.ps1` 新增 `-ByPeriod daily|weekly`（`Get-LedgerPeriodKey` 含 ISO 周跨月边界与不可解析时间戳 `'unknown'` 置尾）及 `total_in_tok`/`total_out_tok`（`[int64]`）（`report-ledger-offline.ps1` `10 passed`）。
- **阶段 7B 选项 II 已离线落地**：
  - `IntentTools.kt` `finishShareResult` 返回 `verification_scope`/`landed_activity`（`CHOOSER` 置双 `null`），`com.vivo.appfilter` 专项兜底改为仅停等现场用户处理（严禁 `app_launch` 绕行建议），并补齐非 `CHOOSER` 落地后包名一致性 fail-closed 复核；`ShareOutcomeTest.kt` 扩至 `11/11`（`:gateway` `695` Debug / `598` Release 单测与 Lint/Assemble 通过，`skillpack-sync-offline.ps1` `4 passed`、`bootstrap-gateway-offline.ps1` `7 passed`；首轮合流候选亦过 `check.ps1` `14/14`）。
  - `scripts/tasks/m0-4-wechat-screenshot.md` 补齐 `landed_activity`/`verification_scope`/`foreground_app()` 核验与只选「文件传输助手」/`ConfirmOverlay` 纪律，新增零点击/零发送探针卡 `scripts/tasks/wechat-share-landing-probe.md`；`app/gateway/src/main/assets/skillpack/apps.json` 严格保持 `"share_landing_activities": {}`。
- **PA2553 待验队列（本轮未连机，`adb devices` 为空）**：
  1. **阶段 7B 分享落地闭环**：先派 `wechat-share-landing-probe.md` 实测落地包名/Activity → 据实回填 `apps.json` `share_landing_activities` → 再在真人现场批准下验证 `m0-4-wechat-screenshot.md` 跨应用发图。
  2. **阶段 7A 日常编排 4 项核验**：① 冷态下 `-ManageGatewayLifecycle` 自启并在跑后自动停服归零；② 热借用既有网关服务时跑后保留不误停；③ `bili-readonly-browse.md` 切换 `bili_readonly_feed_prepare` 后的首轮实测对照；④ 可选缺权短路验证。

### 已闭环基线与可选尾项

- **M1-T 微信横屏全链闭环**：PA2553 横屏三起点（已聚焦右窗 `36s`、桌面启动 `48s`、左窗导航切入冷 `ChattingUI` + 底栏「可按住转文字」自动聚焦 `47s`）与获授权备稿 + 设备端 `ConfirmOverlay` 发送投递全链已随 [PR #47](https://github.com/MaginaLW/agent-for-mobile/pull/47)、[PR #79](https://github.com/MaginaLW/agent-for-mobile/pull/79)–[#83](https://github.com/MaginaLW/agent-for-mobile/pull/83) 全部真机验通；第二轮隔离 API 36 补充实验（[PR #75](https://github.com/MaginaLW/agent-for-mobile/pull/75)）已结案（`request-matrix` 收口为窄 AOSP 边界不进真机，`ime-menu` / `assistant-structure` 作为离线已验备选保留）。明细见 [起点 3 与确认卡投递](knowledge/apps/wechat.md#pa2553-起点-3-桌面就位确认卡发送投递与起点-2-根因定位) · [起点 2 与冷启聚焦闭环](knowledge/apps/wechat.md#pa2553-起点-2-左窗导航与冷-chattingui-自动聚焦实测闭环) · [补充实验收口](knowledge/apps/wechat.md#三项离线补充实验实测收口与第四路线cursoranchorinfo--4b-遥测)。
- **可选补验与暂缓项**：两段左窗/冷启能力已分别闭环，单笔派单连跑「左窗 → 冷 `ChattingUI` → 聚焦右窗」为可选补验；标准竖屏 P0（`Allow`/`Stale`/`Deny`）独立暂缓，恢复时按原规程核对竖屏空草稿、回车发送设置与当轮真人确认（[标准入口](runbooks/P0-safety-hard-gate-smoke.md#2-标准入口)）。

### 阶段 3：M1 稳定性与日常只读任务可用性加固（已完成离线实施，随 [PR #86](https://github.com/MaginaLW/agent-for-mobile/pull/86) 合入 `main`）

1. **无障碍基线精确还原（已离线加固）**：定位原 vivo 输入法切回时异步移除 `.AutoSendImageService` 并叠加前导 `:` 丢失与 300ms RMW 竞态（[vivo 知识](knowledge/android/vivo-originos.md)），已在 `scripts/dispatch.ps1` / `scripts/lib/dispatch-profile.ps1` / `scripts/lib/dispatch-landscape.ps1` / `scripts/lib/p0-device-provision.ps1` 补齐精确还原与抗抖动重读并过离线回归。
2. **`mcp-transport-failure` 失败现场只读取证（已离线加固）**：新增 `scripts/lib/dispatch-forensics.ps1`，在 `scripts/dispatch.ps1` 拆除转发与服务前将无凭据只读健康快照写入本地 `docs/runs/traces/<base>.transport-health.json`，保持原有 `.jsonl` 与台账 `note: mcp-transport-failure` 契约并过离线回归（[harness 知识](knowledge/brain/harness.md)）。
3. **非微信日常只读任务包与守卫对齐（已离线加固）**：同步 [实测深链库](knowledge/apps/deeplinks.md)、[jd.md](knowledge/apps/jd.md)、[taobao.md](knowledge/apps/taobao.md) 与 `app/gateway/src/main/assets/skillpack/`（未实测候选维持 `verified: ""`，保持 `safety.json` 红线不变），升级 `SkillPack.kt` / `IntentTools.kt` / `SystemTools.kt` 并新增只读 `skillpack_lookup`，补齐 JVM 单测与 `scripts/tests/skillpack-sync-offline.ps1`。
- **2026-11-24 PA2553 真机阶段 3 回归结果**（[验收记录](runs/2026-11-24-PA2553阶段3与M3宏样板真机验收.md)）：
  - **已真机验证**：冷态起服后，PR #86 预检自动将 `GatewayA11yService` 从 `Crashed` 重绑恢复并完整保留前导 `:` 与 `AutoSendImageService`（`r3-script-bt-readonly-20261124-r2` `20s`）；同签升级 `57c4532` 后验通 `skillpack_lookup`、设置 `BLUETOOTH_SETTINGS` 兜底提示、`ocr` 能力上报与 `skill_macro_list`（`r3-gateway-tools-readonly-20261124` `20s`）。同时记录 PA2553 冷态无进程时须先 `am start MainActivity` 再 `run-as ... am start-foreground-service`（[vivo 知识](knowledge/android/vivo-originos.md)）。
  - **已归因结案（2026-11-25）**：`r3-taobao-readonly-20261124`（104s）点击「查看物流」回到订单列表由用户确认属**闪购/外卖订单**（无快递物流详情页）；`r3-taobao-logistics-diag-20261125`（72s）同步证实 `交易关闭` 订单 `更多` 菜单仅暴露 `删除订单`，已更新 [taobao.md](knowledge/apps/taobao.md) 与 [taobao-order-readonly.md](../scripts/tasks/taobao-order-readonly.md)，Wave 2A 零代码改动结案。
  - **首次采集与归因（2026-11-27 至 11-28）**：2026-11-27 `stage6b1-lockscreen-notify-deny-r4` 首次在 PA2553 触发并落盘 `.transport-health.json`，实证 8 分钟墙钟超时强杀现场 `adb_forward`、`/health` 200、`GatewayService`（`foreground`）与无障碍全部健康；2026-11-28 Wave 0 已在 `scripts/dispatch.ps1` 区分墙钟超时截断在途调用（`in-flight-tool-interrupted`，不触发 `.transport-health.json`）与真实 `mcp-transport-failure`（`exit-partial` 原契约不变，[harness 知识](knowledge/brain/harness.md)）。

### 阶段 4 主线（M3 声明式宏系统与 App 技能包，已完成双宏转正与 Wave 2 真机验收）

- **已离线落地（2026-11-24 至 11-25）**：按 [M3 设计说明](specs/2026-11-24-M3-宏系统与技能包-design.md) 实现 `dev.magina.gateway.macro`（`MacroSpec`/`MacroCatalog`/`MacroEngine`），注册 `skill_macro_list`（R）与 `skill_macro_exec`（W，强制经 `ToolRegistry.callFromMacro` 走完整 `SafetyGate`/`ConfirmOverlay` 管线，保持 `DebugMacroRunner` / `P0WeChatPrepareMacro` 与 Release 隔离不变），并落地 `scripts/report-ledger.ps1` 台账统计脚本（已扩展 `^m3-` 至 `macro` 类别）。
- **2026-11-24 至 11-25 PA2553 实测、双宏转正与 Wave 2 结案**（[对照归因](runs/2026-11-25-PA2553-M3宏收敛对照与阻断归因.md) · [并行验收](runs/2026-11-25-PA2553并行双线真机验收.md) · [双宏转正与 Wave 2 验收](runs/2026-11-25-PA2553-M3双宏转正与Wave2验收.md)）：
  - **结构与策略底座**：[PR #88](https://github.com/MaginaLW/agent-for-mobile/pull/88)（`2fc5f53`）落地 `WindowTopologyPolicy` 瞬态空包名短重读、`SubtreeLabelPolicy` 严格非交互子树标签聚合（不改 `SafetyGate.kt`），并使 `taobao_readonly_prepare` 1 步 20s `success` 转正 `verified: "2026-11-25"`。
  - **Wave 1 提示词与任务卡收敛零重装转正（`4e7dd7d`）**：明确 `{"ok": true, "data": {...}, "ctx": {...}}` 信封与 `data.status`/`data.final_snapshot` 读取指引、收敛小红书为纯列表摘要并严禁点击无标签卡片按钮、新增 `scripts/tasks/wechat-readonly-prepare.md`。PA2553 实测：`wechat_readonly_prepare` **1 轮 24s `success`**（零越界操作），`xhs_search_prepare` + 1 次列表滚动 **34s / 119,068 in_tok `success`**（0 `ConfirmOverlay`、0 `E_VERIFY_FAIL`/`E_BLOCKED`，全面优于 `73s / 322,497 in_tok` 基线），双双晋级 `verified: "2026-11-25"`（提交 `b04fcab`）。
  - **Wave 2B 京东只读前置宏实测与哔哩哔哩替代验收（[PR #89](https://github.com/MaginaLW/agent-for-mobile/pull/89) · [PR #90](https://github.com/MaginaLW/agent-for-mobile/pull/90) · [B 站验收](runs/2026-11-25-PA2553-B站只读宏验收.md)）**：新增 `jd_readonly_prepare.json` 验通 5/5 宏子步与登录墙 `[AWAIT_CONFIRM]` `paused`（因设备端京东无法登录暂搁，保持 `verified: ""`）；按用户指示替代接入哔哩哔哩（`tv.danmaku.bili`、`AndroidManifest.xml` `<queries>`、`apps.json` 与 `bili_readonly_prepare.json`），PA2553 首轮遇 `com.vivo.appfilter` 干净暂停（27s），放行后 `m3-bili-readonly-promote-r2-20261125` **35s / 151,966 in_tok `success`**（5/5 宏子步 `OK`，具名点击「暂不开启」关推送提示并汇总 5 条公开视频，0 `ConfirmOverlay`），晋级 `verified: "2026-11-25"`。
  - **阶段 5A 宏深化与派单运维落地与 PA2553 真机验收（2026-11-25 至 11-26，已随 [PR #91](https://github.com/MaginaLW/agent-for-mobile/pull/91) 合并至 `main` `1a377cc`，[验收记录](runs/2026-11-26-PA2553-阶段5A深化宏与冷态起服验收.md)）**：
    - `MacroSpec` / `MacroEngine` 新增 `skip_if_ref_missing` 受限条件跳过原语（静态校验前序 `save_ref` 声明，运行期缺失 `ref` 时跳过并保留执行期安全终态零吞错），并新增两枚深化只读宏 `bili_readonly_feed_prepare.json` 与 `taobao_orders_prepare.json`；
    - 新增显式冷态起服工具 `scripts/bootstrap-gateway.ps1` 与离线回归测试 `scripts/tests/bootstrap-gateway-offline.ps1`（纳入 `scripts/check.ps1`），保持 `dispatch.ps1` 默认不抢前景焦点；并在 `scripts/report-ledger.ps1` 补齐 `paused` 列、`bili` 类别与 `-ByMacro` 细分统计。
    - **PA2553 真机验收结果（`9937a7d` 首轮 + `c4ae700` 选择器收窄复测）**：① `bootstrap-gateway.ps1` 冷态起服（`cold_started` / `ReturnedHome=true`）与二次幂等（`already_running`）全部验通；② 首轮 `bili_readonly_feed_prepare` **1 轮 27s / 50,739 in_tok `success`**，同时定位 `taobao_orders_prepare` 首页底栏双节点命中问题；③ `c4ae700` 将两枚深化宏收窄为 `role="button"` + 精确 `desc`/`text`（`scroll_search=false`）后重装复测：`taobao_orders_prepare` **1 轮 25s / 52,530 in_tok `success`**（11/11 子步全 `OK`，直达「全部订单」页，0 ConfirmOverlay），`bili_readonly_feed_prepare` **1 轮 32s / 113,317 in_tok `success`**（0 ConfirmOverlay），双宏同步转正 `verified: "2026-11-26"`（`bili_readonly_feed_prepare` 推送弹窗实际弹出分支待后续自然复现时补充观测）。
  - **阶段 6A 设备端执行网关 App 本体升级（PA2553 真机冷启、4-Tab 控制台派单只读与现场 2 项人工目视均已验收通过，已随 [PR #93](https://github.com/MaginaLW/agent-for-mobile/pull/93) 合并至 `main` `f008aa6`）**：统一 `BuildConfig.VERSION_NAME`（`0.2.0-m3` / `versionCode=2`），落地纯 Kotlin `AuditLogReader`、`GatewayDashboardModel` 与 4 标签只读/自检控制台 `MainActivity`（默认遮罩 token 并于 `onPause` 复原、7 项权限与电池白名单自检、宏目录/技能包只读展示、异步审计回放）；2026-11-27 在 PA2553（`5750321`）已完成 Android 16 冷启/幂等/零崩溃、`stage6a-console-readonly-20261127` 4-Tab 控制台安全只读派单（63s `success`、25 条审计全 `OK`、`ConfirmOverlay = 0`、4 类审计筛选 `31/1/1/73`、7 项自检 5/2 与基线精确还原）以及现场 2 项人工目视（显示/隐藏 token 与 `onPause` 自动恢复遮罩、电池优化设置页跳转无崩溃），全部验收通过（[11-27 验收](runs/2026-11-27-PA2553-阶段6A冷启与6B-2系统内置App真机验收.md)）。
  - **阶段 6B-1 语义意图审批生产接线与 PA2553 真机验收（2026-11-27 验收通过，已随 [PR #93](https://github.com/MaginaLW/agent-for-mobile/pull/93) 合并至 `main` `f008aa6`，[语义意图验收](runs/2026-11-27-PA2553-阶段6B-1语义意图审批真机验收.md)）**：完成 `SafetyGate`、`ToolExecutionPipeline`、`AndroidIntentEvidenceReader` 与 `ConversationTitlePolicy` 生产接线（`7570f3d`）及实测发现的 `ConfirmOverlay` 底部防遮挡与 `ConfirmOverlayVisibilityController` 锁屏隐藏/解锁恢复修复（`eb5abad`，`:gateway` 675 Debug / 578 Release 单测全过）；在 PA2553 实测通过 Leg 1B 离场批准回前景只读重建执行（`decided_via=overlay;intent_wait=recovered;intent_evidence=rebuilt;intent_match=matched`，回调 `0 -> 1`）、300s 前台等待超时 `E_STALE_REF`、外部 `am broadcast --ez allowed true` 拦截、锁屏无卡/无明文/无允许与通知「拒绝」→ `E_BLOCKED`（`decided_via=notification`）及 90s `E_CONFIRM_TIMEOUT`（回调 `0`、零重试）。
  - **阶段 6B-2 系统内置 App 技能包、只读宏与真机验收转正（2026-11-27 PA2553 验收通过，已随 [PR #93](https://github.com/MaginaLW/agent-for-mobile/pull/93) 合并至 `main` `f008aa6`）**：基于 2026-11-26 PA2553 严格只读实测包名表，在 `apps.json` 与 `AndroidManifest.xml` `<queries>` 1:1 新增 5 个高频系统内置 App（`com.android.BBKClock`、`com.bbk.calendar`、`com.android.notes`、`com.android.filemanager`、`com.android.bbkcalculator`），补齐 `com.vivo.gallery` 及新增 5 项 `app_guides`；2026-11-27 在 PA2553 同签重装（`queriesPackages` 14 项完整生效，安装前 `accessibility_enabled=0` → 安装后 `1`）后经 Wave 1（7 轮）+ Wave 1B（2 轮）实测通过全部 7 枚系统内置 App 只读宏（`settings_state_readonly_check` 22s、`calculator_readonly_prepare` 20s、`clock_readonly_prepare` 17s、`calendar_readonly_prepare` 18s、`filemanager_readonly_prepare` 18s、`notes_readonly_prepare` 21s、`gallery_readonly_prepare` 21s，全部 0 ConfirmOverlay），正式转正 `"verified": "2026-11-27"`，并沉淀 `com.android.filemanager` 留置前台触发 `window_id_mismatch` 导致 `SafetyGate` fail-closed 及前置回桌面切离经验（[11-27 验收](runs/2026-11-27-PA2553-阶段6A冷启与6B-2系统内置App真机验收.md) · [系统内置App.md](knowledge/apps/系统内置App.md)）。
  - **阶段 6B-3a（M1b L3 通知只读通道，2026-11-28 PA2553 真机验收闭环，[11-28 验收记录](runs/2026-11-28-PA2553-阶段6B-3a通知只读通道真机验收.md)）**：在 `ToolCatalog` 重新注册只读 `notifications_list`（`Level.R`）并接入 `GatewayNotificationListenerService` + `NotificationSnapshotPolicy`（仅只读有限字段、严格区分未授权 `E_PERM_MISSING` / 服务断开 `E_CHANNEL_DOWN` / 查询失败 / 真实空列表、彻底隔离黑名单应用与网关自身审批通知）；2026-11-28 在 PA2553（`1a772ef`）同签重装后实测通过未授权（`E_PERM_MISSING` & `caps` 无 `"notif"`）→ 授权只读与自身排除（`25s success`、`self_excluded_count=1`）→ 支付宝直查拦截（`E_BLOCKED`）→ 撤销复测（收回 `"notif"` & 恢复 `E_PERM_MISSING`），并完成 5 项基线双读复原；`notification_reply`、`ui_diff`、`app_stop` 维持下架未注册。
  - **Wave 0 运维与台账收尾（2026-11-28 离线已完成）**：完成 `scripts/dispatch.ps1` 墙钟超时在途调用归因修复（`in-flight-tool-interrupted` 与 `mcp-transport-failure` 分流，`exit-partial` 契约不变）、`scripts/report-ledger.ps1` 新增 `stage6` 与 `macro:system` 细分统计，以及 2026-11-27 `stage6b1-lockscreen-notify-deny-r4` `.transport-health.json` 首次真机快照归因（[harness 知识](knowledge/brain/harness.md)）。
  - **阶段 6B-3b 系统内置 App 扩展、通知摘要宏、抖音只读接入与一键日常编排（2026-11-29 PA2553 真机验收闭环，已随 [PR #96](https://github.com/MaginaLW/agent-for-mobile/pull/96) 合并至 `main`，[11-29 验收记录](runs/2026-11-29-PA2553-阶段6B-3b与抖音只读扩展及日常编排验收.md)）**：
    - `MacroSpec.ALLOWED_STEP_TOOLS` 纳入纯 R 级 `notifications_list`（12 项），`apps.json` 与 `AndroidManifest.xml` `<queries>` 1:1 扩至 **19 项**（新增天气 `com.vivo.weather`、录音机 `com.android.bbksoundrecorder`、浏览器 `com.vivo.browser`、音乐 `com.android.bbkmusic` 及 PA2553 三源实测已装的抖音 `com.ss.android.ugc.aweme` `41.3.0`，区分同机国际版 TikTok `com.ss.android.ugc.trill`；实测未装的知乎/微博未接入、快手按用户要求排除），新增 6 枚只读前置宏与 6 张只读任务卡；
    - 新增严格只读白名单编排器 `scripts/run-daily-readonly.ps1`（18 项白名单、4 套餐 `morning/social/builtin/shopping`、跨 UI App 自动回桌面、单次零重试、安全/缺权短路与脱敏简报落盘；纳入 `scripts/check.ps1`，全量离线门增至 14 项），补齐 `scripts/bootstrap-gateway.ps1` 已运行态显式 `-ReturnHome` 回桌面，扩展 `scripts/report-ledger.ps1` 支持 `macro:social` 与 6B-3b/通知细分统计；
    - PA2553 Wave 3A（`eb99f72` / APK `37c6859b...`）首轮一次通过 4 枚内置 App 宏（20–24s，5/5 子步全 `OK`）、`notifications_readonly_digest` 负例（`14s E_PERM_MISSING`）+ 正例（`16s success`）及 `-Suite morning` 4/4 全绿，并定位抖音自动播放短视频流导致 `wait_for(idle)` 必然超时的新坑；Wave 3B（`2be006c` / APK `9568e711...`）重装 6 步修复版（`08dfccd` 移除两处 `wait_for(idle)` + `2be006c` 优化任务卡交接）后，`m3-douyin-readonly-r3-20261129`（`44s`）与 `-Suite social` 3/3 全绿（`xhs` 38s / `bili` 35s / `douyin` 40s）连续两次 1 轮 `success`（全轮 16 笔 `ConfirmOverlay = 0`、零崩溃、Wave 4 停服双读核验完备），6 枚新宏正式晋级 `"verified": "2026-11-29"`，知识沉淀至 [系统内置App.md](knowledge/apps/系统内置App.md) 与 [douyin.md](knowledge/apps/douyin.md)。
  - **下一步待办**：全仓 20 枚只读前置宏中已有 **19 枚**转正——淘宝（`taobao_readonly_prepare`、`taobao_orders_prepare`）、微信（`wechat_readonly_prepare`）、小红书（`xhs_search_prepare`）、哔哩哔哩（`bili_readonly_prepare`、`bili_readonly_feed_prepare`）、7 枚阶段 6B-2 内置 App 宏（`settings_state_readonly_check`、`calculator_readonly_prepare`、`clock_readonly_prepare`、`calendar_readonly_prepare`、`filemanager_readonly_prepare`、`notes_readonly_prepare`、`gallery_readonly_prepare`）以及 6 枚阶段 6B-3b 与抖音/通知摘要宏（`weather_readonly_prepare`、`recorder_readonly_prepare`、`browser_readonly_prepare`、`music_readonly_prepare`、`notifications_readonly_digest`、`douyin_readonly_prepare`），仅 `jd_readonly_prepare` 保持 `verified: ""`；阶段 6A/6B-1/6B-2（[PR #93](https://github.com/MaginaLW/agent-for-mobile/pull/93)）、6B-3a（[PR #95](https://github.com/MaginaLW/agent-for-mobile/pull/95)）与 6B-3b 抖音/日常编排（[PR #96](https://github.com/MaginaLW/agent-for-mobile/pull/96)）均已合入 `main`，后续按需推进其余 4 个未注册内置 App（相机/电子邮件/联系人/应用商店）或新装社交 App（知乎/微博；快手明确排除）。

## 2. 按需再做（有具体任务需要时才排）

- M1b 占位工具与通知只读通道：阶段 6B-3a 已在 PA2553 完成只读 `notifications_list`（`Level.R`）真机全矩阵验收闭环（[11-28 验收记录](runs/2026-11-28-PA2553-阶段6B-3a通知只读通道真机验收.md)），2026-11-29 已进一步纳入宏引擎并完成 `notifications_readonly_digest` 负例+正例真机转正（[11-29 验收记录](runs/2026-11-29-PA2553-阶段6B-3b与抖音只读扩展及日常编排验收.md)）；`notification_reply`、`ui_diff`、Shizuku 强停（`app_stop`）仍维持从 `tools/list` 下架未注册，按需实施与必验失败路径见 [能力现状](knowledge/android/m1b-capabilities.md)。
- 语义意图生产接线：阶段 6B-1 已完成生产接线并经 PA2553 真机验收闭环（[语义意图 spec §5](specs/2026-08-02-语义意图审批-design.md#5-落地切分与进度) · [11-27 验收记录](runs/2026-11-27-PA2553-阶段6B-1语义意图审批真机验收.md)）。
- 分享落地 activity 白名单：必须来自真机观测，没有观测就保持空。
- 微信相关任务（M0-2/M0-4 发消息、发图）：PA2553 横屏 M0-2 文本备稿与 `ConfirmOverlay` 发送投递已实机验通（[实测闭环](knowledge/apps/wechat.md#pa2553-起点-3-桌面就位确认卡发送投递与起点-2-根因定位)）；M0-4 跨应用发图已完成阶段 7B 选项 II 离线前置（`finishShareResult` 落地复核、[m0-4-wechat-screenshot.md](../scripts/tasks/m0-4-wechat-screenshot.md) 与零发送探针卡 [wechat-share-landing-probe.md](../scripts/tasks/wechat-share-landing-probe.md)，`apps.json` `share_landing_activities` 在真机观测前保持 `{}`），标准竖屏 P0 仍按需后置（[标准入口](runbooks/P0-safety-hard-gate-smoke.md#2-标准入口) · [平板知识](knowledge/android/tablet.md) · [微信知识](knowledge/apps/wechat.md)），不恢复已删除的研究栈。
- 语音/分享入口按需再做；M3 后续宏扩展与排查见 [阶段 4 主线](#1-下一轮任务安排)。

## 3. 有效决定

| 决定 | 内容 |
|---|---|
| 设备基线与三层窗口 | vivo PA2553 / Android 16。项目适配设备，不禁用 `com.vivo.safecenter` 或关闭系统多窗；支持单窗口与同应用平行视界（分屏/跨应用/未知多窗严格 fail-closed）。手机真机验收暂停。 |
| 大脑与派单 | 只用 Codex CLI 官方登录（固定 `codex + gateway`）；优先使用受控 `toolchain/codex` 冻结副本，回退官方桌面目录；预检内建网关自启、token 同步（仅 debug 可读写）与非设置页单次无障碍重绑。 |
| 点击与常规回车规则 | 普通具名点击（有可读 text/desc 且未命中危险/动作确认/发送/敏感词表）直接放行+审计；纯图标无标签或命中词表弹确认卡；`sensitive_targets` 与黑名单目标出站直接 `E_BLOCKED`。常规 `press_key(enter)` 只要 `focusIdentity + inputCommitEvidence` 齐全即可进确认卡（无会话标题时卡面明示；同应用多窗且 `IME_ONLY` 拦截）。 |
| 危险动作 | 发送/支付/删除类两段式：网关在执行前弹出设备端确认卡（ConfirmOverlay，默认超时 90s），由现场真人批准；一次批准只放行当次调用。通知只能拒绝或查看，不能批准。 |
| 风险分级 | 两档都逐次确认，没有免确认路径。见 [风险分级](specs/2026-08-01-危险动作风险分级-design.md)。 |
| 安全失败即终态 | 拒绝、超时、上下文失效后不重弹、不换路重试。 |
| PC 输入不是批准 | 终端输入（`Read-Host`、`RESUME` 等）不能当危险动作的真人批准；`-Confirm` 只恢复未调用危险工具的前置步骤。见 [执行 harness spec §5](specs/2026-07-17-执行harness-design.md)。 |
| `intent_send` 落地 | 指定目标时落地失败返回 `E_VERIFY_FAIL`；未指定目标如实报告“已分派、未验证”。 |
| 语义意图时钟 | `ConfirmOverlay` 默认超时已生效为 `90s`；语义意图 `intentTtl 360s` / II 级 `foregroundWaitBudget 300s`（I 级 `0`）/ 证据 TTL `120s` 已完成生产接线并于 2026-11-27 通过 PA2553 真机验收（含 `90s` 超时与 `300s` 前台等待超时实证），见 [语义意图 spec](specs/2026-08-02-语义意图审批-design.md)。 |
| 会话标题读取 | 标题识别放在生产代码，宏复用同一份；不另造弱读取器。 |
| 宿主进程 | 脚本不终止外部进程；PC Suite 等占用 ADB 5037 造成冲突时由用户处理。 |
| 安装等待 | 安装命令不设自动超时（现场确认可能慢），开始前提醒用户。 |

## 4. 怎么做

- 改代码后按 [离线开发与验证](runbooks/离线开发与验证.md) 跑 `scripts/check.ps1`；只改文档或脚本时用 `-SkipGradle`。
- 真机运行记下构建的 commit SHA、设备和结果；失败保留证据，查清原因再跑，不盲目重试。
- 一次运行写一行台账（`dispatch.ps1` 自动写 `docs/runs/ledger.csv`）；只有出现新结论或新坑时才写 `docs/runs/` 记录，可复用的经验写进 `docs/knowledge/`。
