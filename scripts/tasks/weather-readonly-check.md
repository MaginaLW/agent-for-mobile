# 天气只读核对

打开天气并只读汇总当前页面可见的城市、实时温度、天气状况与未来预报摘要，写进「关键观察」。严禁新增/删除/排序城市、修改定位或通知设置、点击广告或外部跳转卡片。

- 首步直接调用 `skill_macro_exec(name="weather_readonly_prepare", params={})`（不要前置 `skill_macro_list`、`device_info`、`foreground_app` 或 `skillpack_lookup`）；收到 `data.status="completed"` 后直接消费 `data.final_snapshot` 与 `ctx.app`，禁止紧接着重复调用 `ui_snapshot`。
- 若返回 `data.status="handoff_required"`（如命中系统拦截弹窗、定位权限弹窗或遮挡弹窗），立即按站规停下输出 `[AWAIT_CONFIRM]` 或如实报告，绝不自动授权或绕过弹窗。
- **纯只读纪律**：严禁点击添加/编辑/删除城市、设置、分享或广告/资讯跳转按钮。
