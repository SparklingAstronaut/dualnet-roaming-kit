# dualnet-roaming-kit

**双网卡物理分流 + iPhone USB 热插拔无感 Auto-TUN 方案**

让电脑同时挂载两条物理网络，各司其职、互不抢流量：
- **主网络（国内 Wi-Fi）**：永远保持默认最高优先级，负责所有国内网站、系统更新、OneDrive / iCloud / Steam 大下载，以及 **Tailscale 远程桌面与内网直连**。
- **副网络（iPhone USB 漫游热点）**：低优先级挂机，仅由 **Mihomo (Clash Verge Rev) 纯 TUN** 精准分流 Gemini / Claude / OpenAI / GitHub / Google Search / X 等少数海外服务。
- **插线即用、拔线回国内**：插上数据线并开启个人热点后后台自动启用 TUN；拔线后自动关闭 TUN 并清 DNS 缓存，无任何残留代理或弹窗。

---

## ⚠️ 跨平台兼容矩阵（下载前必看！）

> **MacBook / macOS 用户请注意**：切勿下载并尝试运行 `windows/` 目录下的任何 `.ps1` / `.vbs` / `.windows.yaml` 文件！Windows 与 macOS 的物理网卡名、默认网关优先级（InterfaceMetric vs Network Service Order）及 TUN 控制接口完全不同，请按以下目录对应使用：

| 目录 | 适用平台 | 验证状态 | 说明 |
| :--- | :--- | :--- | :--- |
| [`shared/`](shared/) | `[Cross-Platform Template]` | 通用抽象模板 | 不含特定系统进程规则与私有设备信息的跨平台 Mihomo 模板 |
| [`windows/`](windows/) | **`[Windows 10 / Windows 11 - Verified]`** | **✅ 已在 Windows 11 实机完整验证** | 含完整 `windows/mihomo` 配置、管理员安全改网卡/防火墙脚手架、非管理员静默 Auto-TUN 引擎及完整回滚脚本 |
| [`macos/`](macos/) | **`[macOS / MacBook - Experimental]`** | **⚠️ 未在 macOS 实机验证（实验性）** | 根据 macOS `en0`/`iPhone USB`、Service Order、`launchd` 与 Mihomo HTTP API 编写的适配模板与自动开关脚本，欢迎 MacBook 用户测试并反馈 Issue/PR |

---

## 仓库目录结构

```text
dualnet-roaming-kit/
├── README.md
├── LICENSE
├── .gitignore
├── shared/
│   └── dual-nic-roaming.template.yaml            # [Cross-Platform] 跨平台通用分流模板
├── windows/
│   ├── README.md                                 # [Windows - Verified] 完整部署与排障指南
│   ├── mihomo/
│   │   └── dual-nic-roaming.windows.yaml         # [Windows - Verified] Clash Verge Rev 配置文件
│   └── scripts/
│       ├── DualNet-Common.ps1                    # [Windows - Verified] YAML 原子读写 / Mihomo Named Pipe 客户端 / 状态核验
│       ├── DualNet-AutoTun.ps1                   # [Windows - Verified] 插拔/唤醒/锁屏解锁 Auto-TUN 主控制器
│       ├── run-autotun-hidden.vbs                # [Windows - Verified] 无黑框静默启动封装
│       ├── admin-stage2-prep.ps1                 # [Windows - Verified] iPhone-Roaming 网卡重命名 + UWP 回环豁免 + Stage0 备份
│       ├── admin-stage3-commit.ps1               # [Windows - Verified] 网卡 Metric(10/500) + 漫游防偷跑防火墙 + USB 防休眠保护
│       ├── install-autotun.ps1                   # [Windows - Verified] 普通用户 Auto-TUN 计划任务一键安装器
│       ├── admin-rollback.ps1                    # [Windows - Verified] 管理员级状态核验与回滚
│       └── user-rollback.ps1                     # [Windows - Verified] 一键完整回滚入口
└── macos/
    ├── README.md                                 # [macOS - Experimental / 未在 macOS 实机验证] MacBook 使用说明
    ├── mihomo/
    │   └── dual-nic-roaming.macos.yaml.template  # [macOS - Experimental] macOS Mihomo 配置模板
    └── scripts/
        ├── dualnet-autotun-macos.sh              # [macOS - Experimental] 基于 networksetup + Mihomo API 的 Auto-TUN 脚本
        ├── com.dualnet.autotun.plist             # [macOS - Experimental] launchd 监听配置模板
        └── install-macos-autotun.sh              # [macOS - Experimental] LaunchAgent 安装/卸载脚本
```

---

## 快速开始

- **Windows 10 / 11 用户**：直接阅读 [**`windows/README.md`**](windows/README.md) 按 4 步执行即可（已内建 `user-rollback.ps1` / `admin-rollback.ps1` 安全基线备份与一键回滚）。
- **macOS / MacBook 用户**：直接阅读 [**`macos/README.md`**](macos/README.md)（⚠️ 实验版尚未在 macOS 实机验证，请先使用 `--dry-run` 检查硬件接口与 Clash Verge Controller API）。

---

## 隐私与安全声明

- 本仓库已清理所有个人本机路径、Wi-Fi SSID、硬件型号、Tailscale 私有后缀（`*.ts.net` 已保留为通用规则，私有设备主机名仅保留注释占位符）、本地 IP/IPv6 前缀与个人凭据。
- 所有运行时备份（`stage0-*.json`、`guard-manifest.json`、`autotun-*.json`、`*.log`）与个人配置（`*.local.yaml`）均已加入 `.gitignore`。
