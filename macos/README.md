# macOS / MacBook 套件

> ⚠️ **[Experimental / 未在 macOS 实机验证]**
> 本目录下的配置与脚本是为 macOS（MacBook / Apple Silicon / Intel）根据 Mihomo 通用规范与 macOS 网络栈特性编写的适配方案，**尚未在真实 MacBook 上跑过实机端到端测试**。
>
> 同时，请**绝对不要**把 [`../windows/`](../windows/) 下的 `.ps1` / `.vbs` / `dual-nic-roaming.windows.yaml` 直接用到 Mac 上。

---

## 为什么 Windows 和 macOS 必须分开？

| 机制 | Windows（已实机验证） | macOS / MacBook（实验适配） |
| :--- | :--- | :--- |
| **物理网卡名称** | `Wi-Fi` / `iPhone-Roaming` / `Tailscale` | `en0`（Wi-Fi）、`en5` 等（`iPhone USB` 的 BSD 设备名，取决于接口插槽）、`utunX`（Tailscale 动态接口） |
| **默认网关优先级** | PowerShell 设置 `InterfaceMetric`（`10` vs `500`） | 系统设置 → 网络服务顺序，或 `networksetup -ordernetworkservices` 让 `Wi-Fi` 排在 `iPhone USB` 之前 |
| **防偷跑省流保护** | Windows Metered Connection + `DualNet-RoamingGuard` 出站阻止规则 | macOS 系统「低数据模式」（在 `iPhone USB` 详情中开启）+ 可选第三方出站防火墙（LuLu / Little Snitch） |
| **TUN 控制通道** | Mihomo Named Pipe `\\.\pipe\Mihomo`（无认证本地命名管道）+ Clash Verge 配置 | Mihomo External Controller HTTP API（默认 `http://127.0.0.1:9097`，或 Unix Socket） |
| **插拔触发器** | Windows 计划任务监听 `NetworkProfile/Operational` Event 10000/10001 + 唤醒事件 | macOS `launchd` `WatchPaths` 监听 `/Library/Preferences/SystemConfiguration/` + 60 秒轮询兜底 |

---

## 第一步：确认你 Mac 上的真实 BSD 网卡名

插上 iPhone 数据线（解锁 iPhone，信任 Mac，并开启「个人热点」），然后在终端运行：

```bash
networksetup -listallhardwareports
```

记下两项对应的 **Device**（通常是 `en0` 与 `en5` / `en7`）：
- `Hardware Port: Wi-Fi` → `Device: en0`
- `Hardware Port: iPhone USB` → `Device: enX`

同时查看并确保服务顺序中 **Wi-Fi 排在 iPhone USB 之前**，以免插上手机后所有系统更新/iCloud 默认走手机流量：

```bash
networksetup -listnetworkserviceorder
# 如需调整优先级，可参考以下命令（请先看清上面输出的服务名）：
# sudo networksetup -ordernetworkservices "Wi-Fi" "Tailscale" "iPhone USB"
```

并在 macOS「系统设置 → 网络 → iPhone USB → 详细信息」中打开 **低数据模式（Low Data Mode）**。

---

## 第二步：准备并导入 Mihomo Profile

1. 复制 [`mihomo/dual-nic-roaming.macos.yaml.template`](mihomo/dual-nic-roaming.macos.yaml.template) 为本地配置文件（例如 `dual-nic-roaming.local.yaml`）。
2. 修改其中两处物理网卡名：
   - `WIFI_DIRECT` → `interface-name: "en0"`（改成你自己的 Wi-Fi Device）
   - `ROAMING_USB` → `interface-name: "enX"`（改成你的 `iPhone USB` Device）
3. 如果启用了本地 Auto-TUN 脚本，请确保 Clash Verge Rev / Mihomo Party 开启了 **External Controller**（本模板默认 `external-controller: 127.0.0.1:9097`，如带密钥可通过环境变量 `DUALNET_MIHOMO_SECRET` 传给脚本）。
4. 导入到 macOS 版 Clash Verge Rev（需在 Clash Verge Rev 中开启 Service Mode 授权以便脚本无感启停 TUN，否则切 TUN 时会弹系统密码授权框）。

> **Tailscale on macOS 提示**：macOS 上的 Tailscale `utunX` 编号在每次重连时可能会变化，因此模板已通过 `tun.route-exclude-address` 排除 `100.64.0.0/10` / `fd7a:115c:a1e0::/48` 并让 Tailscale 流量直走系统路由，无需硬编码 `utun4`。

---

## 第三步（可选，实验性）：安装 Auto-TUN 后台监听

查看 [`scripts/dualnet-autotun-macos.sh`](scripts/dualnet-autotun-macos.sh) 与 [`scripts/install-macos-autotun.sh`](scripts/install-macos-autotun.sh)：

```bash
cd macos/scripts
chmod +x dualnet-autotun-macos.sh install-macos-autotun.sh

# 建议先手动试跑一次干检查（确认能正确识别 iPhone USB 状态与 Mihomo API）：
./dualnet-autotun-macos.sh --dry-run

# 确认无误后安装 LaunchAgent（默认安装到 ~/.local/share/dualnet-kit）：
./install-macos-autotun.sh
```

查看运行日志：

```bash
tail -f ~/Library/Logs/dualnet-autotun.log
```

卸载：

```bash
./install-macos-autotun.sh --uninstall
```

---

## 欢迎贡献 macOS 实机反馈

如果你在 MacBook（尤其是 macOS Sequoia / Sonoma + Apple Silicon）上实测了本目录脚本：
- 欢迎提交 Issue / PR 报告实际的 `iPhone USB` 热插拔事件延迟、`external-controller` 权限细节、`dscacheutil` 行为与任何 bug。
