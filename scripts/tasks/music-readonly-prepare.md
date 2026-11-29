# 音乐只读前置核对

打开音乐并只读核对当前拉起状态与首屏结构状态（如当前标签页与页面状态），写进「关键观察」。严禁播放/切歌、收藏、评论、关注、下载、创建/修改/删除歌单或进入付费/会员页。

- 首步直接调用 `skill_macro_exec(name="music_readonly_prepare", params={})`（不要前置 `skill_macro_list`、`device_info`、`foreground_app` 或 `skillpack_lookup`）；收到 `data.status="completed"` 后直接消费 `data.final_snapshot` 与 `ctx.app`，禁止紧接着重复调用 `ui_snapshot`。
- 若返回 `data.status="handoff_required"`（如命中系统拦截弹窗、权限弹窗、开屏遮挡或登录墙），立即按站规停下输出 `[AWAIT_CONFIRM]` 或如实报告，绝不代登录或处理验证码。
- **纯只读纪律**：严禁点击播放、收藏、评论、分享、下载、删除、设置或会员/充值按钮。
