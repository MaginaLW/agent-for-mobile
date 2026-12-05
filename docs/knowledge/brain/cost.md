# 成本模型与实测校准

> 原估来自[方向一设计说明 §5](../../specs/2026-07-16-方向一-手机执行器与订阅大脑-design.md)；实测来自 M0（2026-07-16，Sonnet 5，headless JSON 精确计量）。

## 原估 vs 实测

| | 原估 | M0 实测 |
|---|---|---|
| 单任务成本 | $0.15–0.5（10–15 步） | a11y/深链型便宜；**纯视觉型 $3+/任务** |
| Pro $20/月容量 | ≈ 40–130 任务 | **≈ 6 个微信级纯视觉任务** |

实测明细（headless JSON）：任务 2 微信发消息 $6.44 / 186 轮（含中文输入反复排障）；任务 4 截图发微信 $1.26 / 35 轮；预检 $0.76。合计 ≈ $8.5。任务 1/3/5（设置/小红书/京东，a11y 或深链可用）由主会话代驾未单独计量，但明显便宜。

## M0.5 harness 复测（2026-07-17，dispatch.ps1 + 站规 v1，台账 ledger.csv）

- 只读微任务（查蓝牙状态）：**$0.44 / 5 轮 / 22s**——a11y 直读设置首页摘要，未进子页。
- 任务 4 复测（截图发微信）：**$2.01 / 55 轮 / 305s，任务成功但触 $2 上限**，报告被截断在终点线。比 M0 基准（$1.26/35 轮）多烧的轮次：工具预热 ToolSearch ~5 轮 + 截图坐标缩放排障 ~8 轮 + 微信选图器回弹 ~10 轮。三项均已固化对策（站规 v2：设备号直供、批量预热、坐标换算；任务卡改走相册分享路径），下轮预期回落到 $1.3 上下。
- 预算护栏实测有效：$0.05 上限 2 轮即熔断（$0.077 停）；$2 上限恰好兜住跑偏任务。
- 结论不变：纯视觉（微信类）仍贵一个量级；护栏默认 $2 合理。

## Codex 订阅通道计量边界（2026-08-28）

- `dispatch.ps1 -Brain codex -Executor gateway` 走 ChatGPT 订阅通道，CLI JSONL 提供 token usage，
  但不提供可写入台账的单次 API 美元成本；因此 `cost_usd` 留空。
- Codex 没有美元硬上限，DryRun、提示词与结果摘要显示“订阅通道/无 API 硬上限”。原只服务 Claude 的 `-MaxBudgetUsd` 已于 2026-11-15 随 Claude 分支删除。
- Codex 仍受 1–60 分钟墙钟、整棵 Job 进程树归零，以及 stdout 16 MiB / stderr 4 MiB 的机械上限约束。

## M3 生产前置宏实测降本校准（PA2553，2026-11-25 至 11-26）

- 小红书 5 笔记总结：基线 `73s / 322,497 in_tok`（2026-11-19 `xhs-tokyo-five-unassisted`）→ `xhs_search_prepare` `34s / 119,068 in_tok`（2026-11-25，纯列表摘要）。
- 淘宝订单物流直达：基线 `90s`（2026-11-18）→ `taobao_orders_prepare` `25s / 52,530 in_tok`（2026-11-26 `m3-taobao-orders-promote-r2-20261126`，11/11 子步直达「全部订单」）。
- 哔哩哔哩公开推荐流：`bili_readonly_prepare` `35s / 151,966 in_tok`（2026-11-25）→ `bili_readonly_feed_prepare` `27s / 50,739 in_tok`（首轮免滚屏）与 `32s / 113,317 in_tok`（复测 1 次滚屏）。

## PA2553 日常编排与 M0-4 实测校准（2026-11-29 与 2026-12-05）

- `-Suite morning`（`settings`/`weather`/`calendar`/`notifications` 4 项串行全绿）：2026-11-29 累计 **`76s`**（`188,819 in_tok`，单项 `17–21s`）；2026-12-05 冷态自启收尾复测累计 **`76s`**（`194,540 in_tok`，单项 `18–21s`，`cold_started_and_stopped`）。
- 抖音公开推荐流（`douyin_readonly_prepare` 6 步版日常编排）：**`21–40s / 52,606–53,920 in_tok`**（2026-11-29 `-Suite social` `40s / 52,606 in_tok`；2026-12-05 Wave 3 `21s / 53,920 in_tok`；另 11-29 单轮复测 r3 为 `44s / 52,579 in_tok`）。
- 哔哩哔哩公开推荐流（`bili_readonly_feed_prepare` + 延迟「暂不开启」弹窗关闭 + 单次滚屏汇总 5 条）：2026-12-05 Wave 3 **`35s / 140,100 in_tok`**（对比 11-29 `-Suite social` `bili_readonly_prepare` `35s / 115,281 in_tok`）。
- 微信 M0-4 截图分享发图全链（`share_file` Activity 落地校验 + OCR 点选「文件传输助手」+ `screen_capture` + 现场 `ConfirmOverlay`「允许」+ 发送后核对）：2026-12-05 **`59s / 263,403 in_tok`**（`stage7b-m04-wechat-screenshot-r2-20261205`，对比 M0.5 纯视觉基准 `305s` / `$2.01`）。
- **阶段 9A `-Suite morning -SessionMode single-session` 单会话 A/B 实测对照（2026-12-05）**：
  - `daily-20261205-220634-morning`（`single-session`，4 项全绿，`cold_started_and_stopped`，1 轮 / 8 次工具调用，0 `ConfirmOverlay`）：**`dispatch=1`、`46s`、`162,786 in_tok`（`137,472 cache_read` / `25,314 uncached_in_tok`，cache hit `84.4%`）、`906 out_tok`**。
  - 对照阶段 8 `per-task` 同口径基线（`daily-20261205-165243-morning`：`dispatch=4`、`84s`、`209,997 in_tok`、`125,696 cache_read`、`84,301 uncached_in_tok`、`792 out_tok`）：派单数 **4→1（`-75.0%`）**、耗时 **`84s→46s`（`-45.2%`）**、总输入 token **`209,997→162,786`（`-22.5%`）**、未缓存输入 token **`84,301→25,314`（`-70.0%`）**。
- **阶段 9B 搜索宏与微信受控工作流实测（2026-12-05 至 2026-12-06）**：
  - 淘宝关键词检索（`taobao_search_prepare` + `taobao://s.taobao.com` 一步直达）：`47s / 176,463 in_tok`（`无线鼠标`，含 1 次补滚屏）与 **`30s / 61,626 in_tok`**（`降噪耳机`，单次宏直接出结果）。
  - B 站关键词检索（`bili_search_prepare`，`Search Icon` 选择器修正并重装后于 2026-12-06 转正）：**`47s / 133,807 in_tok`**（`26,415 uncached_in_tok`，`东京三日游` 单次宏 `completed` 直达搜索页，对比修正前大脑兜底 `92s / 279,783 in_tok` 与 `66s / 312,360 in_tok` 耗时降约 `49%`、总输入 token 降约 `52%`）。
  - `-Suite search -Keyword "降噪耳机"`（3 项串行 `per-task` 全绿）：2026-12-05 累计 **`141s / 501,618 in_tok / 93,426 uncached_in_tok / 2,170 out_tok`**（`xhs` `45s / 127,632`；`bili-search` 修正前兜底 `66s / 312,360`；`taobao-search` `30s / 61,626`）。
  - 微信受控快捷工作流 `run-wechat-controlled.ps1 -Action send-text`（PA2553 横屏「文件传输助手」+ `IME_CURSOR_ANCHOR` + `ime_commit_ocr` + 现场 `ConfirmOverlay`，2026-12-06）：**`109s / 274,110 in_tok`（`16,446 uncached_in_tok` / `257,664 cache_read` / `930 out_tok`）**，`confirmed_and_verified` 全链闭环。
- 持续校准入口：`scripts/report-ledger.ps1`（支持 `-ByMacro`、`-ByPeriod daily|weekly`、`-ByStage`、`-RecentDays` 与 `-JsonSummary`）与 `scripts/report-daily-dashboard.ps1`（本地日常只读仪表盘汇总）。

## 结论（M0 发现 #12，可行性级别）

- 纯视觉任务比原估**高一个数量级**——每轮都带截图是成本主因（微信 a11y 树为空所致，见 [../apps/wechat.md](../apps/wechat.md)）。
- **深链库、宏回放、a11y 树优先不是优化项，是可行性前提。**
- 重度使用需 Max 档订阅，或把 grounding 类子任务路由到便宜模型（Haiku）。
- 降本杠杆排序：宏回放（零 token）> 深链（省整段导航）> a11y 树（比截图便宜一个量级）> 提示缓存 > 模型路由。
