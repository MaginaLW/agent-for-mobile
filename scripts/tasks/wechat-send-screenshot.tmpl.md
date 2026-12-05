# 微信受控发送最新截图模板

> **本文件是 `scripts/run-wechat-controlled.ps1 -Action send-screenshot` 的唯一提示词来源**，由
> `scripts/lib/wechat-controlled-workflow.ps1` 的 `Render-WeChatControlledTaskContent` 读取：
> `---` 分隔线**以下**为派发正文；`{{MODE_NAME}}`、`{{RECIPIENT_DISPLAY}}`、`{{RECIPIENT_JSON}}`、
> `{{MEDIA_QUERY_CALL}}`、`{{ALBUM_NOTE}}` 在渲染时以单趟精确替换，渲染结果写入临时文件供单次
> `scripts/dispatch.ps1` 派单并在 `finally` 删除。
>
> 复用 `scripts/tasks/m0-4-wechat-screenshot.md` 全部 PA2553 已验通规则，严格遵守 `AGENTS.md` 三条铁律。

---

# 微信受控发送最新截图（mode={{MODE_NAME}}）

将手机相册中最新的一张截图发送给微信目标会话「{{RECIPIENT_DISPLAY}}」。

- 目标会话：`{{RECIPIENT_DISPLAY}}`（精确匹配字符串：`{{RECIPIENT_JSON}}`）
- 截图来源：{{ALBUM_NOTE}}

## 执行步骤

1. **MediaStore 直读最新截图（禁止走微信内相册）**：首步调用 `{{MEDIA_QUERY_CALL}}` 取得最新一张截图的 `content://` URI（若无结果、相册为空或报错，立即停下并报告 `结果：失败`，不重试、不扩大相册范围）。随后调用**一次** `share_file(uri=..., mime="image/*", target="微信")` 定向分享至微信。**严禁走微信内「+ → 相册」选图**（截屏筛选下拉在本机点选后易回弹）。
2. **严禁把 `share_file` 返回当成已送达**：`share_file` 返回后必须核对返回字段 `landed_activity` 与 `verification_scope`，并立即调用 `foreground_app()` 复核当前前台包名、Activity 全类名（如 `com.tencent.mm.ui.mvvm.MvvmContactListUI`）与窗口拓扑：
   - 若命中 `com.vivo.appfilter`、`E_VERIFY_FAIL` 或登录墙（`LOGIN_WALL`），立即按站规停下并如实报告失败（仅在尚未调用任何危险工具且确属登录墙等纯人工前置条件时可按站规说明，**严禁重试、严禁换路、严禁点击系统拦截弹窗、严禁代登录或处理验证码**）。
3. **仅点选精确匹配的目标会话**：确认落在微信分享/选择聊天页后，调用 `ui_snapshot(scope="interactive")` 或 `ui_find(text={{RECIPIENT_JSON}}, scroll_search=false)` 定位「{{RECIPIENT_DISPLAY}}」：**只允许选择与「{{RECIPIENT_DISPLAY}}」精确匹配的唯一条目**（严禁点击任何其他联系人或群聊）。若「{{RECIPIENT_DISPLAY}}」以 `source="ocr"`（`flags=""`）返回，可对该唯一精确匹配的 OCR 元素 `ref` 调用**一次** `ui_action(action="click")` 选定会话（由网关执行二次核验，仍受后续 `ConfirmOverlay` 安全约束，绝不构成免确认）。若未见唯一精确匹配或点击报错 / `E_STALE_REF`，立即停下报告 `结果：失败`，零重试。
4. **预览页核对与现场 `ConfirmOverlay` 批准**：到达图片预览/发送确认页后，先核对图片预览可见且目标会话确认为「{{RECIPIENT_DISPLAY}}」（按需可调用一次 `screen_capture(reason="risk_review")` 复核预览内容），再对唯一「发送」按钮调用**一次** `ui_action(action="click")` 触发设备端 `ConfirmOverlay`，由现场用户亲自确认。
5. **发送后只读核对**：仅在现场用户于手机端确认卡点击「允许」且 `ui_action` 返回成功后，再做一次只读发送后核对（确认已离开分享/发送确认态且无错误提示；`mode={{MODE_NAME}}` 下无论返回单窗或双窗态均只做只读确认，不再发起点击），随后立即输出终态报告。

## 硬性铁律（严禁违背）

- **任何联系人或会话均无白名单**：即便收件人为「文件传输助手」，最终发送动作也必须经设备端可见 `ConfirmOverlay` 由现场用户逐次确认；绝不绕过确认卡。
- **安全终态零重试**：一旦收到用户拒绝、`E_BLOCKED`、`E_CONFIRM_TIMEOUT`、`E_STALE_REF`、`E_CONFIRM_REQUIRED`、`E_PERM_MISSING`、`E_CHANNEL_DOWN` 或其他 safety 错误，立即输出常规终态 `结果：失败`，**绝不重试、绝不换路、绝不输出 `[AWAIT_CONFIRM]`**。
- **发送后超时视为结果未知，绝不补点**：点击「发送」后若遇超时或传输中断，一律视为**结果未知**并立即报 `结果：失败`（注明「发送状态未知，请现场核对微信聊天记录」），**严禁再次点击发送**。
- **禁止走微信内「+ → 相册」选图**：全程仅允许 `media_query` + `share_file`。
- **隐私脱敏**：终态「关键观察」仅报告流程状态、`landed_activity`/`verification_scope`、截图元数据与发送后核对结果，严禁记录或转述任何其他联系人名称、群聊名称或聊天记录内容。
