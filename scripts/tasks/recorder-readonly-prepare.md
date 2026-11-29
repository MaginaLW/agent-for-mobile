# 录音机只读前置核对

打开录音机并只读核对当前拉起状态与页面结构元数据，写进「关键观察」。严禁开始/暂停/保存录音，严禁播放、重命名、编辑、分享或删除任何录音文件。

- 首步直接调用 `skill_macro_exec(name="recorder_readonly_prepare", params={})`（不要前置 `skill_macro_list`、`device_info`、`foreground_app` 或 `skillpack_lookup`）。
- 收到返回后读取 `data.status`、`ctx.app` 与 `data.final_snapshot`：
  - 若 `data.status="completed"`，直接消费 `data.final_snapshot` 与 `ctx.app`，禁止紧接着重复调用 `ui_snapshot`；在「关键观察」中仅报告前台包名（`ctx.app` / `data.final_snapshot.package`）、`window_topology`、`blocking_overlay` 与可见元素数量（`count`）等结构状态。
  - 若 `data.status="handoff_required"`（如命中系统拦截弹窗或麦克风/存储权限弹窗），立即按站规停下输出 `[AWAIT_CONFIRM]` 或如实报告。
- **隐私与纯只读硬约束**：严禁摘录私人录音文件名或转写正文；严禁点击录音、播放、编辑、重命名、分享或删除按钮。
