# 淘宝商品关键词只读搜索摘要

打开淘宝，搜索「无线鼠标」，纯列表只读汇总前 5 条商品的标题、价格、店铺与销量信息，在报告「关键观察」里逐条汇总（每条一行并标明「列表摘要」）。只读：严禁下单、立即购买、加入购物车、去结算、支付或跳转支付宝。

- 首步直接调用 `skill_macro_exec(name="taobao_search_prepare", params={"keyword": "无线鼠标"})`（不要前置 `skill_macro_list`、`device_info`、`foreground_app` 或 `skillpack_lookup`）。该宏在非淘宝前台时优先尝试候选搜索深链 `taobao://s.taobao.com?q=%E6%97%A0%E7%BA%BF%E9%BC%A0%E6%A0%87`（未实测候选）。收到 `data.status="completed"` 且附带 `data.final_snapshot` 后，直接消费 `data.final_snapshot` 与 `ctx.app`，核对结果页与关键词「无线鼠标」匹配，禁止紧接着重复调用 `ui_snapshot`。
- 手工站内搜索兜底（仅在宏返回 `data.status="handoff_required"` 且 `data.handoff_allowed=true` 且 `data.blocker_detected=false` 时使用，例如已在淘宝前台触发 `HANDOFF_PRECONDITION` 或候选深链落地失败返回 `E_VERIFY_FAIL`）：若当前不在淘宝前台，先调用 `app_launch(name="淘宝")` 并核对 `ctx.app="com.taobao.taobao"`；随后调用 `ui_snapshot(scope="full")` 定位站内可见搜索框入口进入搜索输入态，调用 `type_text(text="无线鼠标", mode="replace")` 并核对读回一致，点击具名「搜索」按钮提交，等待列表稳定后调用 `ui_snapshot(scope="full")` 核对结果页。
- 阻塞即停：若宏返回 `data.blocker_detected=true`、`data.handoff_allowed=false`，或任意阶段命中系统拦截弹窗（`com.vivo.appfilter`）、强制遮挡弹窗、账号登录墙或滑块/验证码，立即按站规停下输出 `[AWAIT_CONFIRM]` 或如实报告，绝不代登录或处理验证码。
- 纯列表汇总 5 条商品：跳过广告推广、直播浮窗与活动横幅，直接从商品列表卡片提取前 5 条不同商品的标题、价格、店铺、销量（缺失字段写「未显示」），逐条标明「列表摘要」；若首屏不足 5 条，对 `role=list` 且 `flags` 含 `S` 的商品列表容器执行一次 `scroll(direction="forward")` 后再读 `ui_snapshot(scope="full")` 补足；若最终不足 5 条则如实报告实际条数。
- **严守只读与交易红线**：严禁点击无标签卡片进入商品详情页或触发确认卡；严禁点击下单、立即购买、加入购物车、去结算、支付、确认交易或跳转支付宝。
