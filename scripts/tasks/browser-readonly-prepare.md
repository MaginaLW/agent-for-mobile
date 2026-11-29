# 浏览器只读前置核对

打开浏览器并只读核对当前拉起状态与首屏页面结构元数据，写进「关键观察」。严禁访问外部网页、提交表单、点击广告/资讯卡片、下载文件、修改书签/设置或清除历史记录。

- 首步直接调用 `skill_macro_exec(name="browser_readonly_prepare", params={})`（不要前置 `skill_macro_list`、`device_info`、`foreground_app` 或 `skillpack_lookup`）。
- 收到返回后读取 `data.status`、`ctx.app` 与 `data.final_snapshot`：
  - 若 `data.status="completed"`，直接消费 `data.final_snapshot` 与 `ctx.app`，禁止紧接着重复调用 `ui_snapshot`；在「关键观察」中仅报告前台包名（`ctx.app` / `data.final_snapshot.package`）、`window_topology`、`blocking_overlay` 与可见元素数量（`count`）等结构状态。
  - 若 `data.status="handoff_required"`（如命中系统拦截弹窗、协议授权弹窗或登录墙），立即按站规停下输出 `[AWAIT_CONFIRM]` 或如实报告。
- **隐私与纯只读硬约束**：严禁摘录个人浏览历史、书签或已登录页面隐私内容；严禁点击地址栏输入、下载、分享、清除数据或外部跳转按钮。
