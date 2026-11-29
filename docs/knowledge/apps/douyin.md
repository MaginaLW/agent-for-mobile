# 抖音（com.ss.android.ugc.aweme）

> 来源：PA2553 三源只读摸底与真机实测（2026-11-29，[2026-11-29-PA2553-阶段6B-3b与抖音只读扩展及日常编排验收.md](../../runs/2026-11-29-PA2553-阶段6B-3b与抖音只读扩展及日常编排验收.md)）。已转正 `douyin_readonly_prepare.json`（`verified: "2026-11-29"`）。

## PA2553 实测结论（2026-11-29）

- **三源包名核验与同机 TikTok 区分**：经 `pm list packages`、`dumpsys package`（`installed=true, hidden=false, enabled=0`、`MAIN+LAUNCHER` 唯一激活项 `com.ss.android.ugc.aweme/.splash.SplashActivity`）与 `com.bbk.launcher2`（桌面 `title=抖音`）三源交叉实测，确认接入 `com.ss.android.ugc.aweme`（实测版本 `41.3.0`，`versionCode=410301`，落地主界面 `com.ss.android.ugc.aweme/.main.MainActivity`）。同机另安装有国际版 TikTok（`com.ss.android.ugc.trill`，桌面 `title=TikTok`），**非抖音**，未纳入技能包别名与 `<queries>`。
- **首轮 `com.vivo.appfilter` 干净暂停**：Wave 3A 首轮冷启动抖音（`m3-douyin-readonly-20261129`）触发 vivo 系统跳转拦截弹窗 `com.vivo.appfilter`，`wait_for` 触发 `E_TIMEOUT`，大脑以 `[AWAIT_CONFIRM]` 干净暂停（`24s`，零点击、零绕过、零重试），待现场用户放行后方继续复测。
- **新坑：短视频自动播放流持续刷新无障碍树导致 `wait_for(idle)` 必然超时与 6 步修复方案**：
  - 放行 `com.vivo.appfilter` 后，8 步初版 `douyin_readonly_prepare`（`m3-douyin-readonly-r2-20261129`，`27s`）前 3 步正常进入 `com.ss.android.ugc.aweme/.main.MainActivity`，但第 4 步 `wait_for(idle, 5000ms)` 必然触发 `E_TIMEOUT`（`5047ms`）：抖音进入主界面即自动播放短视频流，进度条与画面动效持续刷新无障碍树（5 秒内 `ctx.revision` 升至 `910`），界面永不静止，致使宏提前返回 `handoff_required` 且未执行后续快照步。
  - **6 步修复方案（`08dfccd` + `2be006c`）**：移除 `douyin_readonly_prepare.json` 两处 `wait_for(idle)`，收敛为确定性 6 步链路：`check_foreground` → `launch_douyin` → `wait_douyin_foreground` → `find_dismiss_notice`（`text="我知道了"`, `role="button"`, `scroll_search=false`, `optional=true`, `save_ref="dismiss_notice"`，经静态校验不命中 `safety.json` 保护词表）→ `dismiss_notice`（`skip_if_ref_missing=true`）→ `read_douyin_snapshot`（`scope="full"`, `capture_as_final_snapshot=true`, `no_login_wall=true`）；同步更新任务卡 `scripts/tasks/douyin-readonly-browse.md`，明确无阻断 `handoff_required` 时补调一次只读 `ui_snapshot`，遇系统拦截或登录墙则立即停机。
  - **复测转正**：重装修复版（APK `9568e711...`）后，单轮复测 `m3-douyin-readonly-r3-20261129`（`44s / 52,579 in_tok`）与一键内容速览套餐 `-Suite social`（`m3-daily-douyin-20261129-104519`，`40s / 52,606 in_tok`）**连续两次 1 轮 `success`**（`ConfirmOverlay = 0`），正式转正 `verified: "2026-11-29"`（注：两轮均未弹出「我知道了」提示，可选弹窗点击分支待后续自然复现时补充观测）。
- **免登录首屏结构与 `~11s` 遍历耗时特征**：
  - 窗口与登录态：`com.ss.android.ugc.aweme/.main.MainActivity` 实测 `window_topology="single"`、`blocking_overlay=false`、`truncated=false`、元素数约 `96`；**免登录即可直接读取公开推荐流视频文案、作者与互动计数**，首屏未出现「我知道了」/青少年/推送弹窗。
  - **遍历耗时特征**：短视频流持续渲染下，单次 `ui_find`/`ui_snapshot` 无障碍遍历耗时约 `10.5–11.9s`（实测 `find_dismiss_notice` `11882ms`、`read_douyin_snapshot` `10728ms`），宏总耗时约 `22.5–23.8s`，端到端 1 轮派单约 `40–44s`。后续规划超时与编排预算时应计入该特征。
- **首屏稳定按钮与顶栏「搜索」双节点风险**：
  - 顶栏频道 Tab（`role="button"` + 唯一 `desc`，非保护词）：`热点，按钮`、`精选，按钮`、`推荐，已选中，按钮`、`经验，按钮`、`直播，按钮`、`商城，按钮`、`团购，按钮`；
  - 播控按钮：`role="button"` + `desc="暂停视频，按钮"`；
  - **顶栏「搜索」双节点风险**：实测同时存在 `role="button" desc="搜索"` 与 `role="Button" desc="搜索"` 双节点；后续若扩展抖音搜索深化宏，必须先真机校验 `ui_find` 唯一性，防止双命中导致 `save_ref` 绑定失败。

## 接入边界与只读守卫

- **`login_wall_keywords` 避坑**：`apps.json` 仅配置明确阻断词（`手机号登录`、`验证码登录`、`一键登录`、`请先登录`、`登录后查看更多`、`扫码登录`），切勿写入裸词 `"登录"` 以免误拦截非阻断入口。
- **严格只读与防双击误触**：
  - 仅公开只读浏览推荐流视频文案、作者与互动计数摘要；
  - **高危写操作按钮严禁点击**：`关注`、`未点赞，喜欢...，按钮`、`评论...，按钮`、`未选中，收藏...，按钮`、`分享...，按钮`；
  - **视频播放区严禁双击**（双击即点赞），严禁点击无标签图标按钮，严禁点赞、关注、评论、收藏、私信、分享、打赏或进入直播打赏/电商下单页。
- **阻塞处理**：遇 `com.vivo.appfilter` 等系统拦截弹窗或强制遮挡登录墙/验证码立即停止交现场用户处理，绝不代登录、不绕过、不重试。

## 同类社交 App 实测边界（2026-11-29 PA2553）

- **知乎 / 微博**：2026-11-29 在 PA2553 经 `pm list packages -3`/全量/`-u`、`pm path com.zhihu.android`/`com.sina.weibo` 与 `com.bbk.launcher2` 三源实测确认**未安装**，暂未接入（未登记 `apps.json`、`<queries>`、宏或任务卡）。
- **快手**：按用户要求**明确排除**，未纳入任何清单、宏、任务卡或日常只读编排白名单。
- **TikTok（`com.ss.android.ugc.trill`）**：虽同机安装但属国际版非抖音，不在中文抖音接入范围内。
