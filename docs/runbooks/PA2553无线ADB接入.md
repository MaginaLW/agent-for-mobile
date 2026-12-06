# PA2553 无线 ADB 接入操作规程

本规程用于指导在 PA2553（Android 16）上通过无线调试（Wireless Debugging）接入托管助手派单链，并与 USB 有线设备共存时保持显式设备锁定与端口隔离。

> [!NOTE]
> **验证状态说明**：
> - 显式 `-Serial` 与独立 `-LocalPort 18848` 已于 2026-12-05 在 PA2553 USB 真机完成只读冒烟验证（`bootstrap-gateway` + `run-daily-readonly -Tasks settings` 全绿，[12-05 验收记录](../runs/2026-12-05-PA2553-阶段9A与9B真机验收.md#6-阶段-9c-显式--serial-与独立--localport-18848-只读冒烟)）；
> - 2026-12-06 已在 PA2553 真机完成无线 ADB 四项核心验收（[12-06 验收记录](../runs/2026-12-06-PA2553-阶段9B微信受控与9C无线ADB真机验收.md#1-阶段-9cpa2553-无线-adb-真机验收44-pass)）：无线连接与 USB 共存、`bootstrap-gateway` 无 `-Serial` 立即 fail-fast（`multiple_devices`）、显式无线 `-Serial` + `-LocalPort 18848` 跑通 `settings`（`20s success`，零 IP 泄漏且配置维持 `8848`），以及 `adb disconnect` 后立即 fail-closed（`device_unavailable`）；
> - 2026-12-06 已完成约 7 小时夜间休眠实测：休眠后原无线端口返回连接拒绝（`10061`），Windows 宿主机 `adb mdns check` 返回 `mdns daemon unavailable`，重开开关并读取最新 `<IP>:<端口>` 后免重新配对一次 `adb connect` 恢复并跑通纯无线 APK 覆盖安装与微信 `send-text`（[单通道 OCR 与纯无线复测验收](../runs/2026-12-06-PA2553-输入栏OCR单通道与2x读回修复验收.md)）。

## 架构边界：为什么网关 `McpServer` 仍只绑定设备回环 `127.0.0.1:8848`

即便改用无线 ADB 接入，Android 侧网关 `McpServer` **绝不**监听 `0.0.0.0` 或局域网 Wi-Fi IP，始终固定绑定手机回环 `127.0.0.1:8848`：

1. **认证与加密边界**：网关 MCP HTTP 端点使用明文 HTTP + Bearer token；将其暴露在局域网接口会直接扩大同网段截获与重放攻击面。
2. **复用 ADB 加密隧道**：无线 ADB（Android 11+ / Android 16 无线调试）在宿主机本地 `adb server` 与手机 `adbd` 之间已建立 TLS 加密通道；宿主机只需通过 `adb -s <Serial> forward --no-rebind tcp:<LocalPort> tcp:8848` 把 PC 回环 `127.0.0.1:<LocalPort>` 映射到手机回环 `127.0.0.1:8848`。
3. **配置零漂移**：共享私密配置 `configs/gateway-mcp.json` 保持 `"url": "http://127.0.0.1:8848/mcp"` 不变；当传入独立 `-LocalPort`（如 `18848`）时，仅在当次 Codex CLI 启动参数中临时覆写 `mcp_servers.gateway.url`，不改写磁盘配置。
4. **本地 ADB 服务守卫**：预检与启动前强制检查 `ADB_SERVER_SOCKET` 与 `ANDROID_ADB_SERVER_ADDRESS` 只允许本地回环（或未设置），禁止把本地 Bearer token 或设备控制流转发到远端 ADB server。

## 一、Android 16 无线调试首次配对与连接

在 PA2553 与 PC 处于同一可信局域网时，由现场用户在设备上操作：

1. 打开设备 `设置 -> 开发者选项 -> 无线调试`，开启「无线调试」（按需勾选「在此网络上始终允许」）。
2. **首次配对（仅需一次，或清除配对记录后重新配对）**：
   - 点击「使用配对码配对设备」，记录界面显示的 `<IP>:<PAIR_PORT>` 与 6 位配对码。
   - 在 PC 终端执行：

   ```powershell
   adb pair <IP>:<PAIR_PORT>
   # 按提示输入 6 位配对码
   ```

3. **建立无线连接**：
   - 返回「无线调试」主界面，读取当前连接地址 `<IP>:<CONNECT_PORT>`（注意连接端口与配对端口不同）。
   - 在 PC 终端执行：

   ```powershell
   adb connect <IP>:<CONNECT_PORT>
   adb devices
   ```

   - 若启用了 mDNS 发现，也可在 `adb devices` 中看到形如 `adb-<id>._adb-tls-connect._tcp` 的序列号。

## 二、常见命令行（显式 `-Serial` 与独立 `-LocalPort`）

当 PC 同时连接多台设备（如 USB 有线 + 无线 ADB 共存）时，**不传 `-Serial` 会立即 fail-fast**，必须显式传入 `-Serial` 指定目标设备。若同时运行其他占用了 `8848` 的设备会话，请通过 `-LocalPort`（范围 `1024..65535`）指定独立本地转发端口：

```powershell
# 1. 查看当前在线序列号（USB / IP:port / mDNS）
adb devices

# 2. 冷态起服（指定无线设备，只读状态核查）
& '<project-root>/toolchain/powershell-7.6.5/pwsh.exe' -NoProfile -File scripts/bootstrap-gateway.ps1 `
  -Serial "<IP>:<CONNECT_PORT>" -ReturnHome -Json

# 3. 单次派单（指定无线 -Serial 与独立 -LocalPort 18848；先用 -DryRun 核验）
& '<project-root>/toolchain/powershell-7.6.5/pwsh.exe' -NoProfile -File scripts/dispatch.ps1 `
  -TaskFile scripts/tasks/settings-state-check.md `
  -Serial "<IP>:<CONNECT_PORT>" -LocalPort 18848 -DryRun

& '<project-root>/toolchain/powershell-7.6.5/pwsh.exe' -NoProfile -File scripts/dispatch.ps1 `
  -TaskFile scripts/tasks/settings-state-check.md `
  -Serial "<IP>:<CONNECT_PORT>" -LocalPort 18848

# 4. 日常只读批跑（透传 -Serial 与 -LocalPort）
& '<project-root>/toolchain/powershell-7.6.5/pwsh.exe' -NoProfile -File scripts/run-daily-readonly.ps1 `
  -Suite morning -Serial "<IP>:<CONNECT_PORT>" -LocalPort 18848

# 5. 微信受控快捷工作流（同样强制走设备端 ConfirmOverlay）
& '<project-root>/toolchain/powershell-7.6.5/pwsh.exe' -NoProfile -File scripts/run-wechat-controlled.ps1 `
  -Action send-text -Message "测试消息" -Serial "<IP>:<CONNECT_PORT>" -LocalPort 18848
```

> [!IMPORTANT]
> - 提示词 `{{DEVICE}}`、传输取证快照及终端摘要会自动读取 `ro.serialno` 作为逻辑设备标识，并对任何 `IPv4:port` 端点脱敏为 `<wireless-endpoint>`，不把局域网 IP 写入跟踪文档或控制台摘要。
> - **横屏就位限制**：`PA2553-landscape-prepare` 任务卡仍固定绑定 `-ExpectedDeviceSerial` 与默认本地端口 `8848`；若传入冲突 `-Serial` 或非 `8848` 的 `-LocalPort` 会直接拒绝。

## 三、休眠、端口变化与断连 fail-closed 处理

Android 无线调试端口会在以下场景发生变化：关闭并重开无线调试、切换 Wi-Fi 网络、设备重启，或部分机型深度休眠后重连。

1. **断连 fail-closed 机制**：
   - 未传 `-Serial` 且检测到 `>= 2` 台在线设备时，预检在执行任何 `shell` / `forward` 前直接中止（`multiple_devices`）。
   - 显式传入 `-Serial` 后，`adb -s <Serial> get-state` 返回 `offline`、`unauthorized` 或 `not found` 时直接中止，不静默回退到其他在线设备（如同时插着的 USB 设备）。
   - `adb -s <Serial> forward --no-rebind tcp:<LocalPort> tcp:8848` 若冲突，仅当 `adb forward --list` 存在当前 `<Serial>` 且远端同为 `tcp:8848` 的精确映射时才可借用；跨设备或不同远端端口一律 fail-closed，且收尾绝不删除他机转发映射。
2. **休眠或端口变化后的恢复步骤**：
   - 确认设备亮屏解锁并仍连在同一 Wi-Fi：

   ```powershell
   adb disconnect <OLD_IP>:<OLD_PORT>   # 清理旧的 offline 僵尸条目（可选）
   adb connect <NEW_IP>:<NEW_PORT>      # 使用设备「无线调试」界面当前显示的新端口
   adb devices                          # 确认新连接状态为 device 且无多机歧义
   ```

   - 若出现旧条目与新条目并存导致多机冲突，先 `adb disconnect` 移除旧的失效无线地址，或重新以最新 `-Serial` 发起派单。
   - **长时休眠与 Windows mDNS 实测补充（2026-12-06）**：PA2553 经历约 7 小时夜间休眠后，原无线端返回连接拒绝（`10061`），且 Windows 宿主机 `adb mdns check` 返回 `ERROR: mdns daemon unavailable` 无法自动发现新端口；重开开关并读取当前界面显示的最新 `<IP>:<端口>` 后，因信任公钥仍在设备列表内，直接 `adb connect <NEW_IP>:<NEW_PORT>` 即可免重新配对恢复连接（[单通道 OCR 与纯无线复测验收](../runs/2026-12-06-PA2553-输入栏OCR单通道与2x读回修复验收.md)）。
   - **不可跨单自动重试危险操作**：若在微信受控发送等危险动作期间发生无线断连（`mcp-transport-failure` / `in-flight-tool-interrupted`），结果视为未知，严禁自动重发，必须由现场人在手机上核对实际状态。
