# M0-4 发送相册最新截图

把手机相册中最新的一张截图发送给微信「文件传输助手」。

1. 用 `media_query(type="screenshot", limit=1)` 取得最新截图 `content://` URI（无结果时立即停止并报告）；再调用 `share_file(uri=..., mime="image/*", target="微信")` 定向分享至微信。**不要走微信内「+ → 相册」选图**（截屏筛选下拉在本机点选后易回弹）。
2. **禁止把 `share_file` 返回当成已送达**：`share_file` 返回后必须检查返回字段 `landed_activity`、`verification_scope`，并调用 `foreground_app()` 复核当前前台与窗口拓扑。
   - 若命中 `com.vivo.appfilter`、`E_VERIFY_FAIL` 或登录墙（`LOGIN_WALL`），立即按站规停下并输出 `[AWAIT_CONFIRM]` 或失败报告，**零重试、不换路**。
3. 确认落在微信分享/选择会话页后，**只选择「文件传输助手」**（严禁点击任何其他联系人或群聊）；若「文件传输助手」在 `ui_snapshot` 中以 `source="ocr"`（`flags=""`）返回，可对该 OCR 元素的 `ref` 调用 `ui_action(action="click")` 选定该会话（仍受网关二次核验与 `ConfirmOverlay` 安全约束，不构成免确认）。
4. 到达预览/发送页后，先核对图片预览与目标会话确认为「文件传输助手」，再触发发送；**最终发送动作必须经手机 `ConfirmOverlay` 由现场用户确认**（任何联系人或会话均无白名单），拒绝、超时或上下文失效即终态失败，绝不重试。
5. 现场用户确认发送后，必须再做一次发送后核对（确认离开分享/发送确认态且无错误提示）才可报告完成。
