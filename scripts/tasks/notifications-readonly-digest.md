# 通知只读摘要（L3 通知通道）

只读读取当前设备活跃通知的脱敏概览（通道状态、总数、按来源应用归类的条数与非敏感主题摘要），写进「关键观察」。严禁回复、点击、清除通知或打开系统设置 UI 修改通知使用权。

- 首步直接调用 `skill_macro_exec(name="notifications_readonly_digest", params={})`（不要前置 `skill_macro_list`、`device_info`、`foreground_app`、`skillpack_lookup` 或单独再调 `notifications_list`）；收到 `data.status="completed"` 后直接消费 `data.final_snapshot`（含 `channel_state`、`total_active`、`count`、`self_excluded_count`、`blocked_filtered_count` 与通知列表），禁止紧接着重复调用 `ui_snapshot` 或重复查询。
- **安全与权限终态纪律**：若返回 `E_PERM_MISSING`（通知读取未授权）、`E_CHANNEL_DOWN`（监听服务断开）或 `E_BLOCKED` 等安全/权限错误，必须立即按站规报告「结果：失败」并注明错误码，绝不重试、绝不输出 `[AWAIT_CONFIRM]`、绝不进入系统设置 UI 代开权限或查询金融/支付黑名单应用通知。
- **脱敏与纯只读纪律**：严禁在「关键观察」中摘录验证码、密码、私人聊天全文、手机号或账单金额等敏感原文；仅输出脱敏后的来源统计与高层主题概览。
