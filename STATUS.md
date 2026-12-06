# 项目状态

> 更新 2026-12-06。本页只写：现在能做什么、卡在哪、下一步。待办与有效决定见 [backlog](docs/backlog.md)。
> 2026-11-15 之前的过程记录、平板双窗研究和历史状态已移出主树，需要时用 `git show e1bae37:<路径>` 查看（如 `git show e1bae37:STATUS.md`）。

## 现在能做什么

| 能力 | 状态 | 依据 |
|---|---|---|
| 网关 App（无障碍 + MCP + 宏 + 控制台） | `0.2.0-m3`（`versionCode=2`）；24 个 MCP 工具（L1 系统/技能/宏 12、L2 意图/分享 4、L3 只读通知 1、L4 UI/IME/`wait_for` 6、L6 受控原图 1）；4-Tab 原生只读自检控制台与审计当日统计条；全仓 40 项 aliases/`<queries>` 1:1 映射、5 项高危禁区硬拦截（含系统设置通用宏拦截）、`app_readonly_prepare` 静态绑定通用准备宏，**22 枚独立宏中 21 枚真机转正**，[PR #105](https://github.com/MaginaLW/agent-for-mobile/pull/105)（`bb44b79`，10/21）、[PR #107](https://github.com/MaginaLW/agent-for-mobile/pull/107)（`c1f9efc`，Wave 3 累计 13/21）、[PR #108](https://github.com/MaginaLW/agent-for-mobile/pull/108)（`919e1d8`，Wave 4 累计 18/21）与 [PR #109](https://github.com/MaginaLW/agent-for-mobile/pull/109)（`d79b592`，Wave 5 累计 20/21）已合入 `main`；连同 Wave 6 单应用补验（分支 `codex/tablet-final-netease-verify`），**21/21 新增非强隐私平板 App 全部在 PA2553 真机转正 `2026-12-06`**（Wave 6 闭环最终项 `网易云音乐`，仅 `jd_readonly_prepare` 及通用准备宏 `app_readonly_prepare` 维持 `verified: ""`）；`OcrEngine.isSameRegionRect` 支持双跑嵌套框去重，输入栏与局部读回采用 `OcrReadbackPolicy` 单通道与惰性 2× 放大消除跨通道拼接；支持 `save_ref`、`skip_if_ref_missing`、`optional wait_for(idle\|text_appears)` 双白名单、同应用平行视界与 Ktor CIO 保活 | [M3 宏 spec](docs/specs/2026-11-24-M3-宏系统与技能包-design.md)、[设定对齐 spec](docs/specs/2026-11-16-网关与派单设定对齐-design.md)、[12-05 阶段 9A/9B](docs/runs/2026-12-05-PA2553-阶段9A与9B真机验收.md)、[12-06 阶段 9B/9C](docs/runs/2026-12-06-PA2553-阶段9B微信受控与9C无线ADB真机验收.md)、[12-06 OCR 读回与纯无线验收](docs/runs/2026-12-06-PA2553-输入栏OCR单通道与2x读回修复验收.md)、[12-06 平板 21 应用扩容验收](docs/runs/2026-12-06-PA2553-平板21应用操控扩容真机验收.md)、[12-06 剩余 11 应用补验](docs/runs/2026-12-06-PA2553-平板剩余11应用单应用补验.md)、[12-06 剩余 8 应用补验](docs/runs/2026-12-06-PA2553-平板剩余8应用单应用补验.md)、[12-06 最后 3 应用补验](docs/runs/2026-12-06-PA2553-平板最后3应用单应用补验.md)、[12-06 网易云音乐最终项补验](docs/runs/2026-12-06-PA2553-平板网易云音乐最终项单应用补验.md) |
| 派单、编排与观测（Codex CLI + gateway） | 入口 [dispatch.ps1](scripts/dispatch.ps1)（固定 `codex + gateway`，支持 `-App`/`-Goal`/`-AppMode` 参数化入口，内建预检、非设置前台单次重绑、基线精确还原、传输取证与显式 `-Serial`/`-LocalPort`）；冷态显式起服 [bootstrap-gateway.ps1](scripts/bootstrap-gateway.ps1)；一键日常只读编排 [run-daily-readonly.ps1](scripts/run-daily-readonly.ps1)（20 项白名单、5 套餐含 `-Suite search`、`-SessionMode single-session` 单会话批跑、批锁、生命周期托管、`-JsonSummary`）；微信受控快捷工作流 [run-wechat-controlled.ps1](scripts/run-wechat-controlled.ps1)（独立于只读编排器，2026-12-06 PA2553 现场 `ConfirmOverlay` `confirmed_and_verified` 在横屏与纯无线单窗均已闭环）；台账 [report-ledger.ps1](scripts/report-ledger.ps1) 与仪表盘 [report-daily-dashboard.ps1](scripts/report-daily-dashboard.ps1) | [执行 harness spec](docs/specs/2026-07-17-执行harness-design.md)、[12-06 阶段 9B/9C](docs/runs/2026-12-06-PA2553-阶段9B微信受控与9C无线ADB真机验收.md)、[12-06 OCR 读回与纯无线验收](docs/runs/2026-12-06-PA2553-输入栏OCR单通道与2x读回修复验收.md)、[12-06 平板 21 应用扩容验收](docs/runs/2026-12-06-PA2553-平板21应用操控扩容真机验收.md)、[12-06 剩余 8 应用补验](docs/runs/2026-12-06-PA2553-平板剩余8应用单应用补验.md)、[12-06 最后 3 应用补验](docs/runs/2026-12-06-PA2553-平板最后3应用单应用补验.md)、[12-06 网易云音乐最终项补验](docs/runs/2026-12-06-PA2553-平板网易云音乐最终项单应用补验.md)、[无线 ADB runbook](docs/runbooks/PA2553无线ADB接入.md) |
| 危险动作硬门与语义意图 | 发送/支付/删除/泛化确认/纯图标点击强制两段式：现场可见 `ConfirmOverlay`（90s 超时）是唯一批准来源，锁屏自动隐藏/解锁恢复；语义意图审批生产接线（300s 前台等待 / 360s TTL / 离场重建 / 伪造广播拦截）已闭环；PA2553 横屏微信三起点备稿投递（M0-2）与跨应用截图分享至「文件传输助手」（M0-4，`MvvmContactListUI` Activity 校验）均已真机全链验通 | [微信实测](docs/knowledge/apps/wechat.md)、[11-27 语义意图验收](docs/runs/2026-11-27-PA2553-阶段6B-1语义意图审批真机验收.md)、[12-05 M0-4 实测](docs/runs/2026-12-05-PA2553-阶段7A日常编排与7B微信发图真机验收.md) |
| M1b 通知只读与后置边界 | `notifications_list`（`Level.R`）与 `notifications_readonly_digest` 宏已在 PA2553 完成未授权/授权/黑名单拦截/撤销全矩阵真机验收与转正；`notification_reply`、`ui_diff`、`app_stop`（Shizuku）维持下架未注册 | [能力现状](docs/knowledge/android/m1b-capabilities.md)、[11-28 阶段 6B-3a 验收](docs/runs/2026-11-28-PA2553-阶段6B-3a通知只读通道真机验收.md) |

## 当前实测基线（PA2553 / Android 16）

- **单任务效率**：小红书 5 笔记 `34s / 119k in_tok`（基线 `73s / 322k`）；淘宝全部订单 `25s / 53k`（基线 `90s / 279k`）；淘宝搜商品 `30s / 62k`（`47s` 含滚屏）；B 站推荐流 v2 `23s / 37k`；B 站搜视频 `47s / 134k`；抖音推荐流 `21–40s / 53k`；通知只读摘要 `16s`；微信横屏备稿与发送 `36–48s`；微信受控发文本 `109s / 274k`；M0-4 微信截图分享发图 `59s / 263k`。详见 [cost.md](docs/knowledge/brain/cost.md)。
- **日常编排基线**：`-Suite morning` 4 项在 `per-task` 下 `76–84s / 195k–210k in_tok`；阶段 9A `-SessionMode single-session` 实测降至 **`46s`（`-45.2%`）/ `163k in_tok`（`-22.5%`）/ `25k` 未缓存 token（`-70.0%`）**；`-Suite search` 3 项（`降噪耳机`）实测 **`141s`（3/3 `success`）**，近 7 天日常批跑 `10/10` 批次成功（100%，`18/18` 编排条目完成）。

## 卡在哪与已知边界

- **阶段 9、输入栏 OCR 读回与全仓代码瘦身均已闭环（无阻断瓶颈）**：阶段 9A/9B/9C（[PR #99](https://github.com/MaginaLW/agent-for-mobile/pull/99)）、输入栏 OCR 单通道/2× 读回修复（[PR #101](https://github.com/MaginaLW/agent-for-mobile/pull/101)）及全仓代码瘦身与去过度抽象（[PR #102](https://github.com/MaginaLW/agent-for-mobile/pull/102) 净减 **-63.06%** / 生产 **-53.68%** / 测试 **-72.65%**、[PR #103](https://github.com/MaginaLW/agent-for-mobile/pull/103) 修复 `report-ledger.ps1` 0/1 项分组 StrictMode 解包，并在 PA2553 纯无线完成冷态起服、`morning` 单会话 `4/4` `45s` 与横屏微信受控 `send-text` `confirmed_and_verified` 真机回归）均已合入 `main`；当前转入阶段 10 按需能力。
- **ROM 与页面边界（已归因，非阻断）**：
  - `com.android.settings` 前台会触发 `com.vivo.safecenter` 撤销无障碍，状态与通知只读一律走 L1/L3 API-first（[vivo 记录](docs/knowledge/android/vivo-originos.md)）；
  - `com.android.filemanager` 留置前台再切独立 App 会触发 `window_id_mismatch`，切离须返回桌面或冷启（[系统内置App.md](docs/knowledge/apps/系统内置App.md)）；
  - 抖音自动播放流持续刷新无障碍树，`douyin_readonly_prepare` 不得使用 `wait_for(idle)`（[douyin.md](docs/knowledge/apps/douyin.md)）；
  - 京东因设备端未登录保持 `jd_readonly_prepare` `verified: ""`；淘宝闪购/外卖与 `交易关闭` 订单无快递物流页（[taobao.md](docs/knowledge/apps/taobao.md)）；
  - OriginOS `com.vivo.appfilter` 与首启弹窗相关补验推进已在 Wave 3（[PR #107](https://github.com/MaginaLW/agent-for-mobile/pull/107) `c1f9efc`，累计 13/21）、Wave 4（[PR #108](https://github.com/MaginaLW/agent-for-mobile/pull/108) `919e1d8`，累计 18/21）与 Wave 5（[PR #109](https://github.com/MaginaLW/agent-for-mobile/pull/109) `d79b592`，累计 20/21）合入 `main`；Wave 6（分支 `codex/tablet-final-netease-verify`）对最终项 `网易云音乐`（`com.netease.cloudmusic`）完成单应用隔离补验，正常完成 `app_readonly_prepare` 5/5 `completed`（`MainActivity`，134 元素）并转正 `2026-12-06`，**21/21 新增非强隐私平板 App 全部在 PA2553 真机转正 `2026-12-06`**，仅 `jd_readonly_prepare`（未登录）与通用准备宏 `app_readonly_prepare` 维持 `verified: ""`（[12-06 平板 21 应用扩容验收](docs/runs/2026-12-06-PA2553-平板21应用操控扩容真机验收.md) · [12-06 剩余 11 应用补验](docs/runs/2026-12-06-PA2553-平板剩余11应用单应用补验.md) · [12-06 剩余 8 应用补验](docs/runs/2026-12-06-PA2553-平板剩余8应用单应用补验.md) · [12-06 最后 3 应用补验](docs/runs/2026-12-06-PA2553-平板最后3应用单应用补验.md) · [12-06 网易云音乐最终项补验](docs/runs/2026-12-06-PA2553-平板网易云音乐最终项单应用补验.md)）。

## 下一步

1. **平板 21 应用扩容收口交付（分支 `codex/tablet-final-netease-verify`）**：Wave 6 单应用隔离补验已将最终项 `网易云音乐`（`com.netease.cloudmusic`）转正 `2026-12-06`，**21/21 新增非强隐私平板 App 全部在 PA2553 真机转正**（仅 `jd_readonly_prepare` 与通用准备宏 `app_readonly_prepare` 维持 `verified: ""`），当前分支待审合并 `main`（[12-06 网易云音乐最终项补验](docs/runs/2026-12-06-PA2553-平板网易云音乐最终项单应用补验.md)）。
2. **阶段 10（按需远期，防过度建设）**：PC 定时只读早报（锁屏/离线即跳过不补跑）、脱敏 trace 离线宏草案脚本、Tailscale 跨网只读评估；以及其余 3 个摸底未注册强隐私内置 App（相机/电子邮件/联系人）、低频弹窗自然复现、横屏左窗→冷启单笔连跑与标准竖屏 P0（`notification_reply` / `ui_diff` / `app_stop` 维持下架）。

## 已闭环阶段索引

| 阶段 / PR | 核心交付与真机验收结论 | 验收记录 |
|---|---|---|
| 平板 21 应用操控扩容 Wave 5（[PR #109](https://github.com/MaginaLW/agent-for-mobile/pull/109)，merge `d79b592`） | 单 App 隔离补验再转正 `高德地图`/`电子书` 2 项，累计 **20/21** 在 PA2553 转正 `2026-12-06` 并合入 `main`（最终 1/21 `网易云音乐` 留待 Wave 6） | [12-06 最后 3 应用补验](docs/runs/2026-12-06-PA2553-平板最后3应用单应用补验.md) |
| 平板 21 应用操控扩容 Wave 4（[PR #108](https://github.com/MaginaLW/agent-for-mobile/pull/108)，merge `919e1d8`） | 单 App 隔离补验再转正 `夸克`/`番茄免费小说`/`翻译机`/`红果免费短剧`/`智慧生活` 5 项，累计 **18/21** 在 PA2553 转正 `2026-12-06` 并合入 `main`（3 项待补验留待 Wave 5） | [12-06 剩余 8 应用补验](docs/runs/2026-12-06-PA2553-平板剩余8应用单应用补验.md) |
| 平板 21 应用操控扩容 Wave 3（[PR #107](https://github.com/MaginaLW/agent-for-mobile/pull/107)，merge `c1f9efc`） | 单 App 隔离补验再转正 `Google`/`Google地图`/`TikTok` 3 项，累计 **13/21** 在 PA2553 转正 `2026-12-06` 并合入 `main`（8 项待补验留待 Wave 4） | [12-06 剩余 11 应用补验](docs/runs/2026-12-06-PA2553-平板剩余11应用单应用补验.md) |
| 平板 21 应用操控扩容首批转正（[PR #105](https://github.com/MaginaLW/agent-for-mobile/pull/105)，merge `bb44b79`） | 40 项 aliases/`<queries>` 1:1 对齐、5 项高危禁区硬拦截、`app_readonly_prepare` 通用宏与 `-App`/`-Goal`/`-AppMode` 参数化派单合入 `main`；PA2553 首批转正 10/21 | [12-06 平板 21 应用扩容验收](docs/runs/2026-12-06-PA2553-平板21应用操控扩容真机验收.md) |
| 全仓代码瘦身与去过度抽象（[PR #102](https://github.com/MaginaLW/agent-for-mobile/pull/102), [#103](https://github.com/MaginaLW/agent-for-mobile/pull/103)） | 全仓 `.kt`+`.ps1` 由 73,081 行减至 26,998 行（**-63.06%**，生产 -53.68%、测试 -72.65%，225→118 文件），拆除历史诊断栈与冗余抽象，`check.ps1` 15/15 PASS（提速 31.6%）；PA2553 纯无线回归完成冷态起服、`morning` 单会话 4/4（`45s / 23.4k` 未缓存）与横屏双窗微信 `send-text` 现场 `ConfirmOverlay` 闭环（`65s` / `confirmed_and_verified`） | [12-06 PR #102 真机回归](docs/runs/2026-12-06-PA2553-代码瘦身PR102真机回归验收.md) |
| 输入栏 OCR 单通道与纯无线复测（[PR #101](https://github.com/MaginaLW/agent-for-mobile/pull/101)） | `OcrEngine.recognizePass` + `OcrReadbackPolicy` 单通道/惰性 2× 读回修复（`Task` 回调安全回收）、PA2553 约 7h 休眠端口轮换与 Windows mDNS 实测、纯无线 `-Mode standard` 微信 `send-text` `confirmed_and_verified`（`52s` / `decided_via=overlay`） | [12-06 OCR 读回与纯无线验收](docs/runs/2026-12-06-PA2553-输入栏OCR单通道与2x读回修复验收.md) |
| 阶段 1–3（[PR #18](https://github.com/MaginaLW/agent-for-mobile/pull/18), [#21](https://github.com/MaginaLW/agent-for-mobile/pull/21), [#86](https://github.com/MaginaLW/agent-for-mobile/pull/86)） | PA2553 非微信主验收、本地测试台 `ConfirmOverlay` Allow/Stale/Deny、无障碍精确还原、传输健康快照与深链技能包对齐 | [非微信主验收](docs/runs/2026-11-18-PA2553非微信主验收.md) · [小红书实测](docs/runs/2026-11-18-PA2553小红书只读验收.md) · [本地确认卡](docs/runs/2026-11-19-PA2553本地确认卡验收.md) · [阶段 3 验收](docs/runs/2026-11-24-PA2553阶段3与M3宏样板真机验收.md) |
| 横屏微信全链（[PR #47](https://github.com/MaginaLW/agent-for-mobile/pull/47), [#75](https://github.com/MaginaLW/agent-for-mobile/pull/75), [#79](https://github.com/MaginaLW/agent-for-mobile/pull/79)–[#83](https://github.com/MaginaLW/agent-for-mobile/pull/83)） | 固定 OCR 裁区、4B 封口、4A `IME_CURSOR_ANCHOR`、分窗切片与繁简折叠、三起点就位 + `ConfirmOverlay` 发送投递闭环 | [微信实测](docs/knowledge/apps/wechat.md) · [OCR 对照](docs/runs/2026-11-20-OCR固定裁区离线对照.md) |
| 阶段 4–5A（`94b8dcd`, `57c4532`, [#88](https://github.com/MaginaLW/agent-for-mobile/pull/88)–[#91](https://github.com/MaginaLW/agent-for-mobile/pull/91)） | 核心模块拆分、M3 宏引擎 + `skip_if_ref_missing`、`bootstrap-gateway.ps1`、双宏与深化宏真机转正（淘宝/微信/小红书/B 站） | [11-25 并行](docs/runs/2026-11-25-PA2553并行双线真机验收.md) · [11-25 Wave2](docs/runs/2026-11-25-PA2553-M3双宏转正与Wave2验收.md) · [11-25 B 站](docs/runs/2026-11-25-PA2553-B站只读宏验收.md) · [11-26 5A](docs/runs/2026-11-26-PA2553-阶段5A深化宏与冷态起服验收.md) |
| 阶段 6A / 6B-1 / 6B-2（[PR #93](https://github.com/MaginaLW/agent-for-mobile/pull/93)） | 4-Tab 控制台冷启与现场目视、语义意图审批 + 锁屏隐藏真机全量验证、7 枚内置 App 只读宏转正 | [11-27 6A+6B2](docs/runs/2026-11-27-PA2553-阶段6A冷启与6B-2系统内置App真机验收.md) · [11-27 6B1](docs/runs/2026-11-27-PA2553-阶段6B-1语义意图审批真机验收.md) |
| 阶段 6B-3a / 6B-3b（[PR #95](https://github.com/MaginaLW/agent-for-mobile/pull/95), [#96](https://github.com/MaginaLW/agent-for-mobile/pull/96)） | `notifications_list`（R）全矩阵验收、新增 4 枚内置 App + 通知摘要 + 抖音 6 步宏转正、`run-daily-readonly.ps1` 上线 | [11-28 6B3a](docs/runs/2026-11-28-PA2553-阶段6B-3a通知只读通道真机验收.md) · [11-29 6B3b](docs/runs/2026-11-29-PA2553-阶段6B-3b与抖音只读扩展及日常编排验收.md) |
| 阶段 7A / 7B（[PR #97](https://github.com/MaginaLW/agent-for-mobile/pull/97)） | 日常编排批锁与生命周期托管、Codex 0.171 双块解包、`finishShareResult`、微信分享 `MvvmContactListUI` 与 M0-4 现场发图闭环 | [12-05 7A+7B](docs/runs/2026-12-05-PA2553-阶段7A日常编排与7B微信发图真机验收.md) |
| 阶段 9A / 9B / 9C（[PR #99](https://github.com/MaginaLW/agent-for-mobile/pull/99)） | `-SessionMode single-session` 单会话降本 A/B、淘宝/B 站搜索宏与 `taobao://s.taobao.com` 转正（21/22 宏）、微信受控快捷工作流（`OcrEngine` 双框去重 + 现场 `ConfirmOverlay` 闭环）、全链路 `-Serial`/`-LocalPort` 与无线 ADB 4/4 真机验收 | [12-05 9A/9B](docs/runs/2026-12-05-PA2553-阶段9A与9B真机验收.md) · [12-06 9B/9C](docs/runs/2026-12-06-PA2553-阶段9B微信受控与9C无线ADB真机验收.md) |
| 阶段 8A / 8B-1（[PR #98](https://github.com/MaginaLW/agent-for-mobile/pull/98)） | `optional wait_for(idle\|text_appears)` 双白名单、`screenTexts()` 非稀疏清零、`bili_readonly_feed_prepare` v2 转正、本地仪表盘与控制台日统计条 | [12-05 8A/8B1](docs/runs/2026-12-05-PA2553-阶段8A与8B1真机验收.md) |

## 已放弃或暂停

- **平板双窗（微信同 App 双 OS window）适配**：NO-GO，研究栈已于 2026-11-15 精简删除（[PR #17](https://github.com/MaginaLW/agent-for-mobile/pull/17)）；生产网关采纳单窗口与同应用平行视界策略。
- **M2（Claude/Termux 上机）与手机批次 4（语义意图四腿）**：已取消 / 暂停（手机真机验收暂停，统一以 PA2553 为准）。

## 里程碑

| 里程碑 | 状态 |
|---|---|
| M0 mobile-mcp 真机验收 | 完成（2026-07-16，4.5/5，[记录](docs/runs/2026-07-16-M0.md)） |
| M1 自研网关 | 完成核心与日常闭环（PA2553 日常只读、`notifications_list`、M0-4 微信截图分享、`.transport-health.json` 归因均已实机闭环） |
| M1-T 平板 | 完成横屏主链（同应用平行视界、横屏微信三起点 + 备稿 + `ConfirmOverlay` 发送投递闭环；标准竖屏 P0 按需暂缓） |
| M2 大脑上机 | 取消 |
| M3 宏、入口、技能包 | 阶段 9 全线闭环 + 平板 21 应用操控扩容（40 项 aliases/`<queries>` 1:1 映射、22 枚独立宏中 21 枚转正、[PR #105](https://github.com/MaginaLW/agent-for-mobile/pull/105) `bb44b79` 10/21 + [PR #107](https://github.com/MaginaLW/agent-for-mobile/pull/107) `c1f9efc` 累计 13/21 + [PR #108](https://github.com/MaginaLW/agent-for-mobile/pull/108) `919e1d8` 累计 18/21 + [PR #109](https://github.com/MaginaLW/agent-for-mobile/pull/109) `d79b592` 累计 20/21 已合入 `main`，Wave 6 分支 `codex/tablet-final-netease-verify` 闭环最终项 `网易云音乐`，**21/21 新增非强隐私平板 App 全部在 PA2553 真机转正 `2026-12-06`**，仅 `jd_readonly_prepare` 与通用准备宏 `app_readonly_prepare` 维持 `""`；淘宝/B 站搜索与微信受控 `send-text` 实测闭环、9A 单会话 A/B 与 9C USB/无线 ADB 验收通过） |
