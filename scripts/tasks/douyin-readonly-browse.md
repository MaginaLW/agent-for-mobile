# 抖音公开推荐流只读浏览

打开抖音，直接从公开首页/推荐流只读汇总当前可见视频的标题或文案要点、作者名与可见互动信息（每条一行写进「关键观察」）。严格纯只读，严禁双击、点赞、收藏、关注、评论、私信、分享或进入直播/购物/充值页。

- 首步直接调用 `skill_macro_exec(name="douyin_readonly_prepare", params={})`（不要前置 `skill_macro_list`、`device_info`、`foreground_app` 或 `skillpack_lookup`）；收到 `data.status="completed"` 后直接消费 `data.final_snapshot` 与 `ctx.app`，禁止紧接着重复调用 `ui_snapshot`。
- 若 `data.final_snapshot` 仅包含当前首条公开视频且需补充更多条数，可对可滚动内容容器（`flags` 含 `S`）执行最多 2 次 `scroll(direction="forward")` 并读取 `ui_snapshot(scope="full")` 逐条汇总；跳过广告推广、直播间入口与带货商品挂车卡片。
- 断点接管与阻断分流：
  - 若返回 `data.status="handoff_required"` 且 `data.handoff_allowed=true`、`blocker_detected=false`，同时当前前台已是 `com.ss.android.ugc.aweme`（无系统拦截弹窗且无强制登录墙），允许按 `next_hint` 补调一次只读 `ui_snapshot(scope="full")` 读取当前首屏公开视频信息并完成摘要（读回后如发现强制登录墙或拦截弹窗再立即按站规停下）。
  - 若命中 `com.vivo.appfilter` 等系统拦截弹窗、`blocker_detected=true` 或强制遮挡登录墙，立即按站规停下输出 `[AWAIT_CONFIRM]` 或如实报告，绝不代登录或处理验证码。
- **纯只读与防双击误触硬约束**：抖音视频画面**双击=点赞**，严禁任何双击或点击画面中央/空白区域；严禁点击无标签图标按钮（`text=""` 且 `desc=""`）；严禁点赞、收藏、关注、评论、私信、转发/分享、进入直播间或触发打赏/购物/充值页面。
