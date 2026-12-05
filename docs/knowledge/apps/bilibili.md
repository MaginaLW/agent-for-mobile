# 哔哩哔哩（tv.danmaku.bili）

> 来源：PA2553 真机实测（2026-11-25，[2026-11-25-PA2553-B站只读宏验收.md](../../runs/2026-11-25-PA2553-B站只读宏验收.md)；2026-11-26，[2026-11-26-PA2553-阶段5A深化宏与冷态起服验收.md](../../runs/2026-11-26-PA2553-阶段5A深化宏与冷态起服验收.md)；2026-12-05，[2026-12-05-PA2553-阶段8A与8B1真机验收.md](../../runs/2026-12-05-PA2553-阶段8A与8B1真机验收.md)）。已转正 `bili_readonly_prepare.json`（`verified: "2026-11-25"`）与 `bili_readonly_feed_prepare.json`（v2，`verified: "2026-12-05"`）。

## PA2553 实测结论（2026-11-25 至 2026-11-26）

- **公开列表免登录可读**：PA2553 上无需登录即可通过 `bili_readonly_prepare` 5/5 步稳定拉起首页公开推荐流；跳过首页顶栏非阻断入口后，经 1 次列表滚动直接汇总出 5 条不同视频的标题、UP 主、播放量与时长（`35s / 151,966 in_tok`、`result=success`、0 `ConfirmOverlay`、0 `E_VERIFY_FAIL`/0 `E_BLOCKED`）。
- **深化只读前置宏 `bili_readonly_feed_prepare`（2026-11-26 转正）**：在首页稳定后以 `optional + save_ref` 配合 `role="button" + text="暂不开启"`（`scroll_search=false`）探测推送弹窗（避免弹窗弹出时被 OCR 融合双产出 `role="button"` 与 `role="text"` 双命中误跳过），并借助 `skip_if_ref_missing` 在弹窗未出现时安全跳过 `ui_action`；PA2553 `m3-bili-feed-promote-20261125`（`27s / 50,739 in_tok` `success`）及收窄选择器复测 `m3-bili-feed-promote-r2-20261126`（`c4ae700`，`32s / 113,317 in_tok` `success`，`skipped_steps=["find_dismiss_push_prompt","dismiss_push_prompt"]`，0 `ConfirmOverlay`）均直接消费 `final_snapshot`（并按需滚屏补齐）汇总 5 条公开视频，转正 `verified: "2026-11-26"`；两轮实测中「暂不开启」弹窗均未弹出（`E_NOT_FOUND`），弹窗实际弹出时的 `role="button"` 命中分支待后续自然复现时补充观测。
- **应用内推送提示**：宏返回后若首页出现「开启推送通知」提示，执行器具名点击「暂不开启」即可继续读取推荐列表（不触发确认卡）。**2026-12-05 PA2553 实测闭环**（[12-05 阶段 7A/7B 验收](../../runs/2026-12-05-PA2553-阶段7A日常编排与7B微信发图真机验收.md)）：`bili_readonly_feed_prepare` 首次自然遇到「打开推送通知」弹窗时定位到两类边界——① 弹窗晚于 `find_dismiss_push_prompt`（`E_NOT_FOUND`）而在 `wait_after_dismiss_settle` 期间弹出；② 弹窗动画亦可能令 `wait_bili_settle`（`wait_for(idle)`）触发 `E_TIMEOUT` 并返回 `handoff_required(handoff_allowed=true, blocker_detected=false)`（前台 `androidx.activity.ComponentDialog`）。现已在 [bili-readonly-browse.md](../../../scripts/tasks/bili-readonly-browse.md) 收口为「仅当上述三项精确放行条件成立时，先 `ui_snapshot(scope="full")` 核实并允许单次具名点击 `role="button"`/`flags` 含 `C` 的『暂不开启』；其余情形严格默认停下」；同日 PA2553 单项冷启复测 `m3-daily-bili-20261205-130149` **1 轮 35s `success`**（`a-000026..a-000029 OK` + 单次 `scroll` 汇总 5 条公开视频，`ConfirmOverlay = 0`）。
- **动态信息流下 `wait_for(text_appears)` 触发 `vision_error`（2026-12-05 阶段 8A Wave 1/Wave 2 实测）**：在 B 站冷启过渡帧使用 `wait_for(text_appears)` 时，`GatewayA11yService.screenTexts()` 会因短暂 `fgSparse()` 进入 OCR 截图，而动态推荐流同时刷新 `revision` 触发 `GatewayError: 截图或快照组装期间页面 revision 已变化`，使 `wait_for` 附带 `timeout_kind="vision_error"` 并被 `MacroEngine` 严格拒绝跳过。B 站宏收敛为 `optional wait_for(idle)` + `ui_find` + `read_bili_snapshot` 8 步组合并补齐 `screenTexts()` 非稀疏清零 `lastVisionSenseError` 后，PA2553 Wave 2（APK `54574d56...`）**1 轮 23s / 37,068 in_tok `success`**（`skill_macro_exec` `completed`，`wait_bili_settle` 因 `condition_timeout` 安全跳过，大脑零追加快照直出 5 条公开视频，`ConfirmOverlay = 0`），正式转正 `verified: "2026-12-05"`（[阶段 8A/8B-1 验收](../../runs/2026-12-05-PA2553-阶段8A与8B1真机验收.md)）。
- **系统跳转拦截**：从网关主界面冷启动跳转哔哩哔哩时可能命中 vivo `com.vivo.appfilter` 弹窗，宏引擎准确返回 `handoff_required(blocker_detected=true)` 并由大脑以 `[AWAIT_CONFIRM]` 优雅暂停，待现场用户放行后重跑即可一次完成。

## 接入边界与只读规则

- **`login_wall_keywords` 避坑**：`apps.json` 仅配置明确阻断词（`手机号登录`、`扫码登录`、`一键登录`、`请先登录`、`登录后即可`），切勿写入裸词 `"登录"` 以免把顶栏非阻断入口误判为登录墙。
- **纯列表浏览纪律**：仅汇总公开列表卡片已有的标题、UP 主、播放量或时长摘要；严禁点击无标签卡片或进入播放页，不点赞、不投币、不收藏、不关注、不发弹幕/评论，不进入大会员或付费充值页。
- **阻塞处理**：遇 `com.vivo.appfilter` 等系统拦截弹窗或强制遮挡登录弹窗立即停下交现场用户处理，绝不代登录或处理验证码。
