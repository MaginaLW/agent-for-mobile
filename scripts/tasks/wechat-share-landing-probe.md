# PA2553 微信分享落地页观测探针（只观测、零点击、零发送）

仅观测 PA2553 上 `share_file(..., target="微信")` 实际拉起的前台包名、Activity 全类名与候选列表形态，为后续收紧 `share_landing_activities` 提供真机事实。

## 步骤

1. 调用 `media_query(type="screenshot", limit=1)` 获取最新一张截图的 `content://` URI；若无截图或报错，立即停下并如实报告，不继续。
2. 调用 `share_file(uri=..., mime="image/*", target="微信")`。
   - 若返回 `E_VERIFY_FAIL` 或当前前台为 `com.vivo.appfilter`（系统拦截弹窗），**立即停下**并如实报告错误与前台信息，**绝不重试、不点击弹窗**。
3. `share_file` 成功返回后，立即依次只读调用 `foreground_app()` 与 `ui_snapshot(scope="interactive")`（各仅一次），记录以下字段到终态「关键观察」后**立即停止**：
   - `foreground_app()` 返回的精确 `package` 与精确 `activity` 全类名（FQCN）
   - `share_file` 返回的 `landed_activity` 与 `verification_scope`
   - `window_topology`（以及多窗/分屏窗口分布元数据）
   - 候选列表中是否出现「文件传输助手」

## 硬性约束

- **严格零发送 / 零联系人点击**：在 `share_file` 之后严禁执行任何写入或点击操作；**严禁点击任何联系人、严禁点击「文件传输助手」、严禁点击发送按钮**。
- **隐私脱敏**：终态「关键观察」只报告上述元数据与「文件传输助手」是否出现，严禁记录或转述任何其他联系人名称、群聊名称或聊天正文。