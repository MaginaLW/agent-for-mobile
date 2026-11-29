# 知识库索引（渐进式披露入口）

> **载入纪律：按需读单册，不整目录读。** 遇到左列情况才载入右列文件；没遇到就不读。AGENTS.md 文档地图只指到本文件。

## 载入路由

| 遇到什么情况 | 载入 |
|---|---|
| Android 平板接入、姿态/大屏/多窗/任务栏/浮动 IME | [android/tablet.md](android/tablet.md) |
| vivo / OriginOS 权限、安全策略或历史手机真机操作 | [android/vivo-originos.md](android/vivo-originos.md)（含 PA2553 无障碍撤销调研） |
| Android 版本级行为疑问（剪贴板/开关权限/a11y/截图节流）、adb/uiautomator 工具链坑 | [android/common.md](android/common.md) |
| 判断网关 M1b 工具当前可用性、占位返回与后续验收范围 | [android/m1b-capabilities.md](android/m1b-capabilities.md)（2026-09-27 源码静态核对） |
| 要用系统命令（dumpsys/cmd/svc/am/pm/settings）、Shizuku、IME 切换 | [android/sys-cli.md](android/sys-cli.md)（🔵 多为查阅未实测） |
| 换测试机 / 其他安卓厂商 | [android/other-vendors.md](android/other-vendors.md) |
| 操作微信 | [apps/wechat.md](apps/wechat.md) |
| 操作小红书 | [apps/xiaohongshu.md](apps/xiaohongshu.md) |
| 操作京东 | [apps/jd.md](apps/jd.md) |
| 操作淘宝 | [apps/taobao.md](apps/taobao.md) |
| 操作哔哩哔哩（B 站） | [apps/bilibili.md](apps/bilibili.md) |
| 操作抖音 | [apps/douyin.md](apps/douyin.md) |
| 操作或查询系统内置 App（设置/相册/闹钟时钟/日历/原子笔记/文件管理/计算器/天气/录音机/浏览器/音乐） | [apps/系统内置App.md](apps/系统内置App.md) |
| 找深链（所有 app + 系统，含 🔵 候选区） | [apps/deeplinks.md](apps/deeplinks.md) |
| 算成本账 / 额度容量 | [brain/cost.md](brain/cost.md) |
| 大脑侧链路（headless/挂载/两段式） | [brain/harness.md](brain/harness.md) |
| 参考 Mika 的任务闭环、知识组织与评测；比较后台屏架构 | [brain/mika.md](brain/mika.md)（2026-11-01 固定 SHA 查阅，🔵 未实测） |
| 涉及 iOS / 苹果 | [ios/README.md](ios/README.md)（非目标边界，勿重复调研） |

## 目录结构与归档规则

```
knowledge/
├─ android/          # 安卓阵营：common · tablet(当前平板基线) · vivo-originos(历史手机基线) · m1b-capabilities · other-vendors · sys-cli
├─ ios/              # 苹果阵营：边界占位
├─ apps/             # 每 app 一册（wechat/xiaohongshu/jd/taobao/…）+ deeplinks 注册表
└─ brain/            # 大脑侧：cost(成本校准) · harness(链路坑) · mika(外部项目参考)
```

1. **新坑归档**：先问"这是谁的坑"——Android 版本的进 `android/common.md`；ROM 特有的进对应厂商册；app 特有的进对应 app 册；成本/链路的进 `brain/`。跨类就拆开各归各家，别写成流水账。
2. **新 app**：`apps/<拼音或通称>.md` 一册；深链统一进 `apps/deeplinks.md`（技能包 assets 的同源，改它记得同步 `app/gateway/src/main/assets/skillpack/`）。
3. **新厂商**：先记 `android/other-vendors.md`，上真机后拆独立册。
4. **实测 vs 查阅分区**：实测结论注设备+日期；云端查阅一律标 🔵 未实测，验证通过才转正。
