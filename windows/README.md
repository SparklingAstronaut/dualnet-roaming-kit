# Windows 套件（Windows 10 / Windows 11 — 已在实机完整验证）

> ⚠️ **仅限 Windows！**
> MacBook / macOS 用户请勿运行本目录下的 `.ps1` / `.vbs` / `.windows.yaml` 文件，请前往 [`../macos/README.md`](../macos/README.md)。

本目录包含已在 **Windows 11 + iPhone USB 热点数传 + Clash Verge Rev（Mihomo Meta）** 实机验证的双网卡物理分流 + 插拔自动开关 TUN 全套配置与运维脚本。

---

## 工作原理一览

1. **物理网卡优先级锁定**（`admin-stage3-commit.ps1`）：
   - 主 Wi-Fi（如 `Wi-Fi` / `WLAN`）：`InterfaceMetric = 10`（系统默认路由、国内网站、高带宽下载、Tailscale / 局域网流量）。
   - iPhone USB 共享网卡（统一重命名为 `iPhone-Roaming`）：`InterfaceMetric = 500`（永远不会抢占电脑默认网关）。
2. **漫游流量防偷跑防火墙**（`DualNet-RoamingGuard`）：
   - 仅在 `iPhone-Roaming` 出站方向拦截 Windows Update（`wuauserv` / `BITS` / `DoSvc`）以及本机已发现的高带宽/更新器进程（OneDrive、Steam、GoogleUpdater、Ubisoft、Vortex、iCloud 等 — 自动按本机实际安装情况探测，不强制要求装全）。
   - 同时不会误封浏览器 `chrome.exe`。
3. **Mihomo 纯 TUN + 按网卡绑定出口**（[`mihomo/dual-nic-roaming.windows.yaml`](mihomo/dual-nic-roaming.windows.yaml)）：
   - `WIFI_DIRECT` → 绑定物理 Wi-Fi
   - `ROAMING_USB` → 绑定 `iPhone-Roaming`
   - `TAILSCALE_DIRECT` → 绑定 `Tailscale` 虚拟网卡，并在 `tun.route-exclude-address` 中排除 `100.64.0.0/10` / `fd7a:115c:a1e0::/48` 及内网网段，确保 Tailscale 远程桌面直连不绕行也不受影响。
   - **重要**：本方案故意**不**覆盖 Chrome / 系统代理，依赖 Mihomo TUN 接管，从而让插拔行为极其干净。
4. **零存在感插拔 Auto-TUN 引擎**（`DualNet-AutoTun.ps1` + `DualNet-Common.ps1` + 计划任务）：
   - **插上 iPhone 并开启 USB 热点**：监听 `NetworkProfile/Operational` 连接事件 + 唤醒/解锁兜底 → 确认 `iPhone-Roaming` 有真实可用 IPv4/默认网关后，**自动开启** `tun.enable: true` 并同步 `config.yaml` / `verge.yaml`。
   - **拔掉数据线 / 关闭热点**：自动向 Mihomo Named Pipe 发送 `tun.enable: false`、关闭持久配置并刷新 DNS 缓存 → 电脑瞬间恢复普通国内网络状态。

---

## 前置准备

1. 安装 **Clash Verge Rev**（内核 Mihomo / Meta，建议以普通用户自启并在不需要 UAC 时配合 Clash Verge 服务模式或管理员权限使用 TUN）。
2. 安装 **Apple 移动设备驱动**（Windows 安装 Apple Devices / iTunes 之一即可；插上 iPhone 点“信任此电脑”并开启“个人热点 → 仅 USB / 允许其他人加入”后，设备管理器会出现 `Apple Mobile Device Ethernet`）。
3. **（强烈建议）将 `iPhone-Roaming` 设为“按流量计费的网络（Metered Connection）”**：
   - `Windows 设置 → 网络和 Internet → 以太网 → iPhone-Roaming → 按流量计费的连接：开启`，从操作系统层面再加一道防后台更新锁。
4. 在 Chrome 中建议确认两项（尤其用 Pure TUN 分流时）：
   - 关闭 Chrome 内置「使用安全 DNS（DNS-over-HTTPS）」（否则浏览器可能绕过 Mihomo Fake-IP 与按域名 DNS 策略）。
   - 如遇到海外 QUIC/UDP 丢包或直连穿透异常，可在 `chrome://flags` 关闭 `Experimental QUIC protocol`。
5. Tailscale 用户注意：如果你的 Tailnet 使用自定义 MagicDNS 域名或特定设备短主机名，建议把 `dual-nic-roaming.windows.yaml` 中被注释的 `fake-ip-filter` / `nameserver-policy` 示例按需取消注释；通用 `*.ts.net` / `+.ts.net` 已默认放行。

---

## 安装步骤

以下默认工作与备份目录为 `%USERPROFILE%\dualnet-backup`（所有脚本均支持通过 `-BackupDir` / `-InstallDir` 自定义，无需修改源码）。

### 第 1 步：导入 Mihomo Profile（Clash Verge Rev）

1. 打开 [`mihomo/dual-nic-roaming.windows.yaml`](mihomo/dual-nic-roaming.windows.yaml)。
2. 检查其中 `WIFI_DIRECT` 的 `interface-name` 是否与你电脑 Wi-Fi 适配器名称一致（中文系统常见为 `WLAN`，英文系统常见为 `Wi-Fi`；可通过 `Get-NetAdapter` 查看）。
3. 在 Clash Verge Rev 的「订阅 / Profiles」中新建或导入该配置文件，并设为当前激活 Profile（不要手动一直开系统代理）。

### 第 2 步：插上 iPhone USB，重命名漫游网卡并配置 UWP 回环（管理员 PowerShell）

```powershell
# 确保当前目录为本仓库 windows\scripts
cd .\windows\scripts

# 以管理员身份运行 PowerShell 执行：
powershell -NoProfile -ExecutionPolicy Bypass -File .\admin-stage2-prep.ps1
```

该脚本会：
- 自动将阶段 0 网卡初始状态备份到 `%USERPROFILE%\dualnet-backup\stage0-adapters.json`
- 将 `Apple Mobile Device Ethernet*` 网卡重命名为固定别名 `iPhone-Roaming`（并记录到 `renamed-adapters.json`）
- 为常用 UWP/Store 应用添加回环豁免（记录到 `uwp-before.txt` 与 `uwp-added.txt`，回滚时精确撤销新增项）

### 第 3 步：设置网卡跃点数与漫游防偷跑防火墙（管理员 PowerShell）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\admin-stage3-commit.ps1
# 如果自动探测不到你的主 Wi-Fi 网卡，可显式指定网卡别名或描述：
# powershell -NoProfile -ExecutionPolicy Bypass -File .\admin-stage3-commit.ps1 -WifiAdapterName "WLAN"
```

该脚本会：
- 将主 Wi-Fi `InterfaceMetric` 设为 `10`、`iPhone-Roaming` 设为 `500`
- 动态探测本机已安装的更新器 / 高带宽客户端，创建带确定性清单（`guard-manifest.json`）的 `DualNet-RoamingGuard` 出站阻止规则

### 第 4 步：安装无感后台 Auto-TUN 引擎（普通用户 PowerShell，无需管理员）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-autotun.ps1
```

该脚本会：
- 将运行脚本部署到 `%USERPROFILE%\dualnet-backup`
- 记录原始 `verge.yaml` 首选项到 `autotun-install-snapshot.json`
- 启用 `enable_silent_start: true` 与 `enable_auto_launch: true`
- 注册 3 个当前用户静默计划任务（通过 `wscript.exe //B run-autotun-hidden.vbs` 启动，无黑框弹窗）：
  - `DualNet-AutoTun-Event`（网络接入/断开事件毫秒级触发）
  - `DualNet-AutoTun-Reconcile`（登录、S3 睡眠唤醒、Modern Standby 507 唤醒对账）
  - `DualNet-AutoTun-Watch`（锁屏解锁防漂移巡检）
- 立即执行一次 `-Mode Reconcile` 对齐当前插拔状态。

---

## 日常使用与特殊软件说明

| 场景 | 表现与做法 |
| :--- | :--- |
| **平时在家有国内 Wi-Fi + 拔掉手机线** | 电脑即普通国内 Windows 机器，Auto-TUN 自动保持关闭。 |
| **需要上 Google / Gemini / Claude / GitHub / X** | 插上 iPhone 数据线并确认热点开启，数秒内 Auto-TUN 自动拉起，`OVERSEAS` 域名与进程走 `iPhone-Roaming`。 |
| **Tailscale 远程桌面（RDP / SSH / Moonlight）** | 在 `100.64.0.0/10` / `*.ts.net` 直连规则下**全天候直走物理网卡 / Tailscale 网卡**，插不插手机、开不开 TUN 都不受影响。 |
| **开国内游戏加速器（UU / 雷神 / 奇游等）或机场客户端** | 本系统仅在你插入手机且激活 `DualNet` Profile 时拉起 Clash Verge TUN。需要开游戏加速器或第三方机场时，请先**拔掉 iPhone 数据线**或临时禁用 `DualNet-AutoTun-*` 任务，避免多个虚拟网卡（Wintun / LSP / WFP）同时接管路由冲突。 |
| **YouTube / Netflix / Google Drive 大流量控制** | 在 Clash Verge Profile 的策略组界面直接切换：`MEDIA_HIGH_BW` 或 `GDRIVE_HIGH_BW` 可随时在 `ROAMING_USB` 与 `REJECT` 间切换。 |

---

## 一键完整回滚

想要完全卸载脚本、停止 Auto-TUN、撤销防火墙规则和还原网卡名字与跃点数时（关闭 Chrome 后以普通用户 PowerShell 执行，如需管理员阶段会弹出一次 UAC）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\dualnet-backup\user-rollback.ps1"
```

仅回滚管理员级改动（网卡别名/跃点数、防火墙、UWP 回环、Clash Verge Service）也可单独在管理员 PowerShell 运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\dualnet-backup\admin-rollback.ps1"
# 支持先无损预检：
# powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\dualnet-backup\admin-rollback.ps1" -PreflightOnly
```

> **提示**：查看后台日志可检查 `%USERPROFILE%\dualnet-backup\autotun.log`；所有 `dualnet-backup` 运行时生成的日志/状态文件已在仓库 `.gitignore` 中忽略，切勿上传他人机器的备份 JSON。
