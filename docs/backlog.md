# 待办与有效决定

> 当前状态见 [STATUS](../STATUS.md)。本文只放待办和仍有效的决定；过程记录不进本文。
> 2026-11-15 精简前的全文用 `git show e1bae37:docs/backlog.md` 查看。

## 1. 下一轮任务安排（阶段 10，按需远期）

> 阶段 9A / 9B / 9C 全部真机实测与交付项已通过 [PR #99](https://github.com/MaginaLW/agent-for-mobile/pull/99) 合入 `main`（详见第 2 节索引）；以下为按需远期规划，防过度建设。

- **平板 21 App 操控扩容闭环交付（[PR #105](https://github.com/MaginaLW/agent-for-mobile/pull/105) `bb44b79` + [PR #107](https://github.com/MaginaLW/agent-for-mobile/pull/107) `c1f9efc` + [PR #108](https://github.com/MaginaLW/agent-for-mobile/pull/108) `919e1d8` + [PR #109](https://github.com/MaginaLW/agent-for-mobile/pull/109) `d79b592` 已合入 `main`，Wave 6 位于 `codex/tablet-final-netease-verify`）**：首批 10/21（`bb44b79`）、Wave 3（`c1f9efc`，累计 13/21）、Wave 4（`919e1d8`，累计 18/21）与 Wave 5（`d79b592`，`高德地图`/`电子书`，累计 20/21）已合入 `main`；Wave 6 单 App 隔离补验完成最终项 `网易云音乐`（`com.netease.cloudmusic`），**21/21 新增非强隐私平板 App 全部在 PA2553 真机转正 `2026-12-06`**（仅 `jd_readonly_prepare` 与通用准备宏 `app_readonly_prepare` 维持 `verified: ""`），详见 [12-06 平板 21 应用扩容验收](runs/2026-12-06-PA2553-平板21应用操控扩容真机验收.md)、[12-06 剩余 11 应用补验](runs/2026-12-06-PA2553-平板剩余11应用单应用补验.md)、[12-06 剩余 8 应用补验](runs/2026-12-06-PA2553-平板剩余8应用单应用补验.md)、[12-06 最后 3 应用补验](runs/2026-12-06-PA2553-平板最后3应用单应用补验.md) 与 [12-06 网易云音乐最终项补验](runs/2026-12-06-PA2553-平板网易云音乐最终项单应用补验.md)。
- **阶段 10（按需远期）**：仅在出现明确日常刚需时再排期：PC 定时只读早报（锁屏/离线即跳过不补跑）、脱敏 trace → 离线宏草案脚本（仅出 `verified: ""` 草案经人审转正，不录批准动作）、Tailscale 跨网只读接入评估。

---

## 2. 已闭环阶段索引（已合并至 `main`）

| 阶段 / PR | 核心交付与真机结论 | 记录 |
|---|---|---|
| 平板 21 应用操控扩容 Wave 5 补验（[PR #109](https://github.com/MaginaLW/agent-for-mobile/pull/109)，merge `d79b592`） | 单 App 隔离补验再转正 `高德地图`/`电子书` 2 项，累计 **20/21** 在 PA2553 转正 `2026-12-06` 并合入 `main`（最终 1/21 `网易云音乐` 留待 Wave 6） | [12-06 最后 3 应用补验](runs/2026-12-06-PA2553-平板最后3应用单应用补验.md) |
| 平板 21 应用操控扩容 Wave 4 补验（[PR #108](https://github.com/MaginaLW/agent-for-mobile/pull/108)，merge `919e1d8`） | 单 App 隔离补验再转正 `夸克`/`番茄免费小说`/`翻译机`/`红果免费短剧`/`智慧生活` 5 项，累计 **18/21** 在 PA2553 转正 `2026-12-06` 并合入 `main` | [12-06 剩余 8 应用补验](runs/2026-12-06-PA2553-平板剩余8应用单应用补验.md) |
| 平板 21 应用操控扩容 Wave 3 补验（[PR #107](https://github.com/MaginaLW/agent-for-mobile/pull/107)，merge `c1f9efc`） | 单 App 隔离补验再转正 `Google`/`Google地图`/`TikTok` 3 项，累计 **13/21** 在 PA2553 转正 `2026-12-06` 并合入 `main` | [12-06 剩余 11 应用补验](runs/2026-12-06-PA2553-平板剩余11应用单应用补验.md) |
| 平板 21 应用操控扩容首批转正（[PR #105](https://github.com/MaginaLW/agent-for-mobile/pull/105)，merge `bb44b79`） | 40 项 aliases/`<queries>` 1:1 对齐、5 项高危禁区硬拦截、`app_readonly_prepare` 通用宏与 `-App`/`-Goal`/`-AppMode` 参数化派单合入 `main`，PA2553 首批 10/21 平板 App 转正 `2026-12-06` | [12-06 平板 21 应用扩容验收](runs/2026-12-06-PA2553-平板21应用操控扩容真机验收.md) |
| 全仓代码瘦身与去过度抽象（[PR #102](https://github.com/MaginaLW/agent-for-mobile/pull/102), [#103](https://github.com/MaginaLW/agent-for-mobile/pull/103)） | 全仓 `.kt`+`.ps1` 代码瘦身 **-63.06%**（生产 -53.68% / 测试 -72.65%，225→118 文件），拆平历史诊断脚手架与重复抽象并修复 `report-ledger.ps1` 0/1 项分组 StrictMode 解包；PA2553 纯无线实测冷态起服、`morning` 单会话 4/4（`45s`）与横屏双窗微信 `send-text` 现场 `ConfirmOverlay` 闭环（`65s`） | [12-06 PR #102 真机回归](runs/2026-12-06-PA2553-代码瘦身PR102真机回归验收.md) |
| 输入栏 OCR 单通道与纯无线复测（[PR #101](https://github.com/MaginaLW/agent-for-mobile/pull/101)） | `OcrEngine.recognizePass` + `OcrReadbackPolicy` 单通道/惰性 2× 读回修复（`Task` 完成回调回收）、约 7h 休眠无线端口轮换观测与纯无线 `-Mode standard` 微信 `send-text` 现场 `ConfirmOverlay` 闭环（`52s`） | [12-06 OCR 读回与纯无线验收](runs/2026-12-06-PA2553-输入栏OCR单通道与2x读回修复验收.md) |
| 阶段 9A / 9B / 9C（[PR #99](https://github.com/MaginaLW/agent-for-mobile/pull/99)） | `-SessionMode single-session` 单会话降本 A/B（派单 `-75%` / 耗时 `-45.2%` / 未缓存 `-70.0%`）、`taobao_search_prepare` + `taobao://s.taobao.com` + `bili_search_prepare` 转正（21/22 宏）、微信受控快捷工作流（`OcrEngine` 双框去重 + 现场 `ConfirmOverlay` 闭环）、全链路 `-Serial`/`-LocalPort` 与无线 ADB 4/4 真机验收 | [12-05 9A/9B](runs/2026-12-05-PA2553-阶段9A与9B真机验收.md) · [12-06 9B/9C](runs/2026-12-06-PA2553-阶段9B微信受控与9C无线ADB真机验收.md) |
| 阶段 8A / 8B-1（[PR #98](https://github.com/MaginaLW/agent-for-mobile/pull/98)） | `optional wait_for(idle\|text_appears)` 双白名单、`screenTexts()` 非稀疏清零、`bili_readonly_feed_prepare` v2（23s / 37k）转正、台账 `-ByStage`/`-RecentDays`、`-JsonSummary`、本地仪表盘与控制台日统计条 | [12-05 阶段 8A/8B-1 验收](runs/2026-12-05-PA2553-阶段8A与8B1真机验收.md) |
| 阶段 7A / 7B 选项 II（[PR #97](https://github.com/MaginaLW/agent-for-mobile/pull/97)） | 日常编排批锁与生命周期托管、台账 `-ByPeriod`、Codex 0.171 双块解包、`finishShareResult`、微信分享落地 `MvvmContactListUI` 入库与 M0-4 现场 `ConfirmOverlay` 发图全链闭环 | [12-05 阶段 7A/7B 验收](runs/2026-12-05-PA2553-阶段7A日常编排与7B微信发图真机验收.md) |
| 阶段 6B-3b 与日常编排（[PR #96](https://github.com/MaginaLW/agent-for-mobile/pull/96)） | 19 项 `<queries>`/技能包对齐、6 枚新宏（天气/录音机/浏览器/音乐/通知摘要/抖音 6 步）转正、`run-daily-readonly.ps1` 与 `-Suite morning/social` 实测全绿 | [11-29 阶段 6B-3b 验收](runs/2026-11-29-PA2553-阶段6B-3b与抖音只读扩展及日常编排验收.md) |
| 阶段 6B-3a 通知通道（[PR #95](https://github.com/MaginaLW/agent-for-mobile/pull/95)） | L3 只读 `notifications_list`（`Level.R`）与 `GatewayNotificationListenerService` 未授权/授权/黑名单拦截/撤销全矩阵验收 | [11-28 阶段 6B-3a 验收](runs/2026-11-28-PA2553-阶段6B-3a通知只读通道真机验收.md) |
| 阶段 6A / 6B-1 / 6B-2（[PR #93](https://github.com/MaginaLW/agent-for-mobile/pull/93)） | 4-Tab 控制台与现场目视、语义意图审批生产接线与锁屏隐藏修复全量验收、7 枚内置 App 只读宏转正 | [11-27 6A+6B-2 验收](runs/2026-11-27-PA2553-阶段6A冷启与6B-2系统内置App真机验收.md) · [11-27 6B-1 验收](runs/2026-11-27-PA2553-阶段6B-1语义意图审批真机验收.md) |
| 阶段 4–5A M3 宏系统（[PR #88](https://github.com/MaginaLW/agent-for-mobile/pull/88)–[#91](https://github.com/MaginaLW/agent-for-mobile/pull/91)） | `dev.magina.gateway.macro`、`skip_if_ref_missing`、`bootstrap-gateway.ps1`、`report-ledger.ps1`、淘宝/微信/小红书/B 站双批宏转正 | [11-25 验收](runs/2026-11-25-PA2553-M3双宏转正与Wave2验收.md) · [11-26 5A 验收](runs/2026-11-26-PA2553-阶段5A深化宏与冷态起服验收.md) |
| 阶段 3 加固（[PR #86](https://github.com/MaginaLW/agent-for-mobile/pull/86)） | 无障碍精确基线还原、`.transport-health.json` 取证与超时在途分流、非微信技能包同步 | [11-24 验收](runs/2026-11-24-PA2553阶段3与M3宏样板真机验收.md) · [harness 知识](knowledge/brain/harness.md) |
| M1-T 微信横屏闭环（[PR #47](https://github.com/MaginaLW/agent-for-mobile/pull/47), [#75](https://github.com/MaginaLW/agent-for-mobile/pull/75), [#79](https://github.com/MaginaLW/agent-for-mobile/pull/79)–[#83](https://github.com/MaginaLW/agent-for-mobile/pull/83)） | 横屏三起点（聚焦右窗 / 桌面 / 左窗冷启聚焦）+ `IME_CURSOR_ANCHOR` + `ConfirmOverlay` 发送投递全链验通 | [微信实测](knowledge/apps/wechat.md) |

## 3. 按需再做（有具体任务需要时才排）

- M1b 下架占位工具：`notification_reply`（须先做 S5 RemoteInput 核定）、`ui_diff`、Shizuku 强停（`app_stop`）仍维持从 `tools/list` 下架未注册，按需实施与必验失败路径见 [能力现状](knowledge/android/m1b-capabilities.md)。
- 其余 3 个已摸底未注册强隐私内置 App（相机/电子邮件/联系人；`应用商店` 已于 2026-12-06 登记并真机转正）与未装社交 App（知乎/微博；快手明确排除）；`jd_readonly_prepare` 登录态补验与 B 站/抖音低频弹窗自然复现补验。
- 横屏「左窗 → 冷 `ChattingUI` → 聚焦右窗」单笔连跑可选补验，以及标准竖屏 P0（`Allow`/`Stale`/`Deny`，[标准入口](runbooks/P0-safety-hard-gate-smoke.md#2-标准入口)）。

## 4. 有效决定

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

## 5. 怎么做

- 改代码后按 [离线开发与验证](runbooks/离线开发与验证.md) 跑 `scripts/check.ps1`；只改文档或脚本时用 `-SkipGradle`。
- 真机运行记下构建的 commit SHA、设备和结果；失败保留证据，查清原因再跑，不盲目重试。
- 一次运行写一行台账（`dispatch.ps1` 自动写 `docs/runs/ledger.csv`）；只有出现新结论或新坑时才写 `docs/runs/` 记录，可复用的经验写进 `docs/knowledge/`。
