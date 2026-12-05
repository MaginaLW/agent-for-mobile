# 哔哩哔哩关键词只读搜索摘要

打开哔哩哔哩，搜索「东京三日游」，从公开搜索结果列表浏览并汇总前 5 条不同视频的标题与可见信息（如 UP 主、播放量或时长，每条一行写进「关键观察」并标明「列表摘要」）。

- 首步直接调用 `skill_macro_exec(name="bili_search_prepare", params={"keyword": "东京三日游"})`（不要前置 `skill_macro_list`、`device_info`、`foreground_app` 或 `skillpack_lookup`）。收到 `data.status="completed"` 且附带 `data.final_snapshot` 后，直接消费 `data.final_snapshot` 与 `ctx.app` 核对结果页确为「东京三日游」搜索结果，禁止紧接着重复调用 `ui_snapshot`；仅当 `data.final_snapshot` 仍出现「打开推送通知」弹窗时，单次点击具名 `role="button"` 且 `flags` 含 `C` 的「暂不开启」后再读一次 `ui_snapshot(scope="full")`（严禁点击「去开启」或无标签图标）。
- 断点接管兜底（核心搜索步骤为必填，任一首页搜索入口、输入框或提交按钮未命中时，宏会立即返回 `data.status="handoff_required"` 且 `data.handoff_allowed=true`，并在 `data.failed_step` 标明断点，不会假装首页完成搜索）：若 `data.blocker_detected=false`，先调用一次 `ui_snapshot(scope="full")` 确认前台已在 `tv.danmaku.bili` 并按断点继续站内安全检索——若出现「打开推送通知」提示则先单次点击具名「暂不开启」，随后定位首页可见具名搜索入口进入搜索页，在搜索输入框调用 `type_text(text="东京三日游", mode="replace")` 并核对读回一致，点击具名「搜索」按钮提交，等待列表稳定后调用 `ui_snapshot(scope="full")` 核对结果页。
- 阻塞即停：若宏返回 `data.blocker_detected=true`、`data.handoff_allowed=false`，或经 `ui_snapshot` 核实命中系统拦截弹窗（如 `com.vivo.appfilter`）、强制遮挡弹窗、账号登录墙或验证码，立即按站规停下输出 `[AWAIT_CONFIRM]` 或如实报告，绝不代登录或处理验证码。
- 纯列表摘要优先：跳过广告、直播或番剧推广卡片，仅提取公开视频列表卡片可见的标题、UP 主、播放量或时长并逐条标明「列表摘要」；若首屏不足 5 条不同视频，对 `role=list` 且 `flags` 含 `S` 的结果列表容器执行一次 `scroll(direction="forward")` 后再调用 `ui_snapshot(scope="full")` 补足；若仍不足 5 条则如实报告实际读到的条数。
- **纯列表只读纪律**：严禁点击 `text=""` 且 `desc=""` 的无标签卡片或进入视频播放页；严禁点赞、投币、收藏、关注、发评论/弹幕或进入大会员/付费充值页。
