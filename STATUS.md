# 项目状态

> 更新 2026-12-05。本页只写：现在能做什么、卡在哪、下一步。待办与有效决定见 [backlog](docs/backlog.md)。
> 2026-11-15 之前的过程记录、平板双窗研究和历史状态已移出主树，需要时用 `git show e1bae37:<路径>` 查看（如 `git show e1bae37:STATUS.md`）。

## 现在能做什么

| 能力 | 状态 | 依据 |
|---|---|---|
| 网关 App（无障碍 + MCP + 宏 + 控制台） | `0.2.0-m3`（`versionCode=2`）；24 个 MCP 工具（L1 系统/技能/宏 12、L2 意图/分享 4、L3 只读通知 1、L4 UI/IME/`wait_for` 6、L6 受控原图 1）；4-Tab 原生只读自检控制台与审计当日统计条；全仓 19 项 aliases/`<queries>` 1:1 映射，**22 枚宏中 19 枚真机转正**（阶段 9B 新增候选 `bili_search_prepare`、`taobao_search_prepare` 与 `jd_readonly_prepare` 保持 `""`）；支持 `save_ref`、`skip_if_ref_missing`、`optional wait_for(idle\|text_appears)` 双白名单、同应用平行视界（跨应用/未知多窗 fail-closed）与 Ktor CIO 保活 | [M3 宏 spec](docs/specs/2026-11-24-M3-宏系统与技能包-design.md)、[设定对齐 spec](docs/specs/2026-11-16-网关与派单设定对齐-design.md)、[12-05 阶段 8A/8B-1 验收](docs/runs/2026-12-05-PA2553-阶段8A与8B1真机验收.md) |
| 派单、编排与观测（Codex CLI + gateway） | 入口 [dispatch.ps1](scripts/dispatch.ps1)（固定 `codex + gateway`，内建预检、非设置前台单次重绑、基线精确还原与传输取证）；冷态显式起服 [bootstrap-gateway.ps1](scripts/bootstrap-gateway.ps1)；一键日常只读编排 [run-daily-readonly.ps1](scripts/run-daily-readonly.ps1)（20 项白名单、5 套餐含 `-Suite search`、批锁、生命周期托管、`-JsonSummary`；阶段 9A/9B 已离线新增 `-SessionMode single-session` 单会话批跑与 `-Suite search` 跨平台检索）；微信受控快捷工作流 [run-wechat-controlled.ps1](scripts/run-wechat-controlled.ps1)（独立于只读编排器，阶段 9B 已离线落地发文本/发图模板，临界动作强制现场 `ConfirmOverlay`）；台账 [report-ledger.ps1](scripts/report-ledger.ps1) 与仪表盘 [report-daily-dashboard.ps1](scripts/report-daily-dashboard.ps1)（已离线新增未缓存 token 与失败三分层口径） | [执行 harness spec](docs/specs/2026-07-17-执行harness-design.md)、[11-29 编排验收](docs/runs/2026-11-29-PA2553-阶段6B-3b与抖音只读扩展及日常编排验收.md)、[12-05 阶段 7A/7B 验收](docs/runs/2026-12-05-PA2553-阶段7A日常编排与7B微信发图真机验收.md) |
| 危险动作硬门与语义意图 | 发送/支付/删除/泛化确认/纯图标点击强制两段式：现场可见 `ConfirmOverlay`（90s 超时）是唯一批准来源，锁屏自动隐藏/解锁恢复；语义意图审批生产接线（300s 前台等待 / 360s TTL / 离场重建 / 伪造广播拦截）已闭环；PA2553 横屏微信三起点备稿投递（M0-2）与跨应用截图分享至「文件传输助手」（M0-4，`MvvmContactListUI` Activity 校验）均已真机全链验通 | [微信实测](docs/knowledge/apps/wechat.md)、[11-27 语义意图验收](docs/runs/2026-11-27-PA2553-阶段6B-1语义意图审批真机验收.md)、[12-05 M0-4 实测](docs/runs/2026-12-05-PA2553-阶段7A日常编排与7B微信发图真机验收.md) |
| M1b 通知只读与后置边界 | `notifications_list`（`Level.R`）与 `notifications_readonly_digest` 宏已在 PA2553 完成未授权/授权/黑名单拦截/撤销全矩阵真机验收与转正；`notification_reply`、`ui_diff`、`app_stop`（Shizuku）维持下架未注册 | [能力现状](docs/knowledge/android/m1b-capabilities.md)、[11-28 阶段 6B-3a 验收](docs/runs/2026-11-28-PA2553-阶段6B-3a通知只读通道真机验收.md) |

## 当前实测基线（PA2553 / Android 16）

- **单任务效率**：小红书 5 笔记 `34s / 119k in_tok`（基线 `73s / 322k`）；淘宝全部订单 `25s / 53k`（基线 `90s / 279k`）；B 站推荐流 v2 `23s / 37k`；抖音推荐流 `21–40s / 53k`；通知只读摘要 `16s`；微信横屏备稿与发送 `36–48s`；M0-4 微信截图分享发图 `59s / 263k`。详见 [cost.md](docs/knowledge/brain/cost.md)。
- **日常编排基线**：`-Suite morning` 4 项（`per-task` 冷态自启收尾）设备端总耗时 `<8s`，端到端 `76–84s / 195k–210k in_tok`（4 次 `codex exec` 冷启），阶段 8 收口后累计批次 `3/3` 成功（100%）。

## 卡在哪与已知边界

- **结构性瓶颈（阶段 9 主攻）**：
  1. `morning` 4 项拆成 4 次 `codex exec` 导致端到端延迟与未缓存 token 放大；
  2. 19 枚转正宏中 17 枚为无参「打开+首屏」只读前置宏，阶段 9B 新增参数化检索宏与微信受控快捷工作流尚待 PA2553 真机验证与宏转正；
  3. 派单/起服/编排仍依赖裸 `adb` 默认单设备，尚未贯通 `-Serial` 与无线 ADB 去线缆。
- **ROM 与页面边界（已归因，非阻断）**：
  - `com.android.settings` 前台会触发 `com.vivo.safecenter` 撤销无障碍，状态与通知只读一律走 L1/L3 API-first（[vivo 记录](docs/knowledge/android/vivo-originos.md)）；
  - `com.android.filemanager` 留置前台再切独立 App 会触发 `window_id_mismatch`，切离须返回桌面或冷启（[系统内置App.md](docs/knowledge/apps/系统内置App.md)）；
  - 抖音自动播放流持续刷新无障碍树，`douyin_readonly_prepare` 不得使用 `wait_for(idle)`（[douyin.md](docs/knowledge/apps/douyin.md)）；
  - 京东因设备端未登录保持 `jd_readonly_prepare` `verified: ""`；淘宝闪购/外卖与 `交易关闭` 订单无快递物流页（[taobao.md](docs/knowledge/apps/taobao.md)）。

## 下一步

1. **阶段 9A（P0，离线已完成，待 PA2553 A/B 实测）**：`-Suite morning -SessionMode single-session -JsonSummary` 对照原 `per-task` 基线，核验耗时与未缓存 token 实测降幅并记录进 [cost.md](docs/knowledge/brain/cost.md)（若降幅不足 20% 或跨 App 误拦则停下复盘）。
2. **阶段 9B（P1，离线实施完成，待 PA2553 真机验证与宏转正）**：已离线落地参数化检索宏（`bili_search_prepare` / `taobao_search_prepare` 与 `-Suite search` 跨平台汇总）及独立微信受控快捷工作流（`scripts/run-wechat-controlled.ps1` 封装 M0-2 发文本 / M0-4 发图，与只读编排器严格隔离，临界动作强制现场 `ConfirmOverlay` 拍板）；待 PA2553 真机实测转正两枚新宏并验证闭环。
3. **阶段 9C（P2）**：全链路显式 `-Serial` + 独立转发端口 + PA2553 原生无线 ADB 长期稳定性实测。
4. **按需尾项与远期（阶段 10 / 暂缓）**：其余 4 个摸底未注册内置 App、低频弹窗自然复现、横屏左窗→冷启单笔连跑、标准竖屏 P0、PC 定时早报与离线 trace 宏草案均按需后置；`notification_reply` / `ui_diff` / `app_stop` 维持下架。

## 已闭环阶段索引

| 阶段 / PR | 核心交付与真机验收结论 | 验收记录 |
|---|---|---|
| 阶段 1–3（[PR #18](https://github.com/MaginaLW/agent-for-mobile/pull/18), [#21](https://github.com/MaginaLW/agent-for-mobile/pull/21), [#86](https://github.com/MaginaLW/agent-for-mobile/pull/86)） | PA2553 非微信主验收、本地测试台 `ConfirmOverlay` Allow/Stale/Deny、无障碍精确还原、传输健康快照与深链技能包对齐 | [非微信主验收](docs/runs/2026-11-18-PA2553非微信主验收.md) · [小红书实测](docs/runs/2026-11-18-PA2553小红书只读验收.md) · [本地确认卡](docs/runs/2026-11-19-PA2553本地确认卡验收.md) · [阶段 3 验收](docs/runs/2026-11-24-PA2553阶段3与M3宏样板真机验收.md) |
| 横屏微信全链（[PR #47](https://github.com/MaginaLW/agent-for-mobile/pull/47), [#75](https://github.com/MaginaLW/agent-for-mobile/pull/75), [#79](https://github.com/MaginaLW/agent-for-mobile/pull/79)–[#83](https://github.com/MaginaLW/agent-for-mobile/pull/83)） | 固定 OCR 裁区、4B 封口、4A `IME_CURSOR_ANCHOR`、分窗切片与繁简折叠、三起点就位 + `ConfirmOverlay` 发送投递闭环 | [微信实测](docs/knowledge/apps/wechat.md) · [OCR 对照](docs/runs/2026-11-20-OCR固定裁区离线对照.md) |
| 阶段 4–5A（`94b8dcd`, `57c4532`, [#88](https://github.com/MaginaLW/agent-for-mobile/pull/88)–[#91](https://github.com/MaginaLW/agent-for-mobile/pull/91)） | 核心模块拆分、M3 宏引擎 + `skip_if_ref_missing`、`bootstrap-gateway.ps1`、双宏与深化宏真机转正（淘宝/微信/小红书/B 站） | [11-25 并行](docs/runs/2026-11-25-PA2553并行双线真机验收.md) · [11-25 Wave2](docs/runs/2026-11-25-PA2553-M3双宏转正与Wave2验收.md) · [11-25 B 站](docs/runs/2026-11-25-PA2553-B站只读宏验收.md) · [11-26 5A](docs/runs/2026-11-26-PA2553-阶段5A深化宏与冷态起服验收.md) |
| 阶段 6A / 6B-1 / 6B-2（[PR #93](https://github.com/MaginaLW/agent-for-mobile/pull/93)） | 4-Tab 控制台冷启与现场目视、语义意图审批 + 锁屏隐藏真机全量验证、7 枚内置 App 只读宏转正 | [11-27 6A+6B2](docs/runs/2026-11-27-PA2553-阶段6A冷启与6B-2系统内置App真机验收.md) · [11-27 6B1](docs/runs/2026-11-27-PA2553-阶段6B-1语义意图审批真机验收.md) |
| 阶段 6B-3a / 6B-3b（[PR #95](https://github.com/MaginaLW/agent-for-mobile/pull/95), [#96](https://github.com/MaginaLW/agent-for-mobile/pull/96)） | `notifications_list`（R）全矩阵验收、新增 4 枚内置 App + 通知摘要 + 抖音 6 步宏转正、`run-daily-readonly.ps1` 上线 | [11-28 6B3a](docs/runs/2026-11-28-PA2553-阶段6B-3a通知只读通道真机验收.md) · [11-29 6B3b](docs/runs/2026-11-29-PA2553-阶段6B-3b与抖音只读扩展及日常编排验收.md) |
| 阶段 7A / 7B（[PR #97](https://github.com/MaginaLW/agent-for-mobile/pull/97)） | 日常编排批锁与生命周期托管、Codex 0.171 双块解包、`finishShareResult`、微信分享 `MvvmContactListUI` 与 M0-4 现场发图闭环 | [12-05 7A+7B](docs/runs/2026-12-05-PA2553-阶段7A日常编排与7B微信发图真机验收.md) |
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
| M3 宏、入口、技能包 | 主体落地（19 项 aliases/`<queries>`、22 枚宏中 19 枚真机转正、一键日常编排与仪表盘已上线；阶段 9A/9B 离线实施完成待真机验收，9C 转向去线缆） |
