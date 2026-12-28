# Pipi

> 基于 **Plannotator** 与 **Pi Coding Agent** 的跨平台原生移动审批与轻量远程控制系统：**用户端零网络与推送配置**，让你随时随地用 **iPhone 纯原生 App** 秒收锁屏提醒、毫秒级原生阅读计划与添加段落批注（支持跨 Agent 独立审批），并轻量驱动远程电脑（macOS / Linux）工作。

---

## 快速开始（电脑端 `pi-pipi` 扩展一键安装）

```bash
# 1. 在 Pi 中安装官方扩展（零运行时依赖，自动下载经 SHA-256 校验的 pipid）
pi install npm:pi-pipi

# 2. 在任意项目目录启动 pi 后执行配对（渲染紧凑型 51×26 二维码 Overlay）
/pipi pair
```

常用命令：`/pipi status`、`/pipi devices`、`/pipi allow [dir]`、`/pipi service [install|uninstall|restart|status]`、`/pipi start`、`/pipi stop`。默认中继为 `https://relay.pipi.896745231.xyz`（亦支持 `--relay <url>` 覆盖）。

> 也可以手动使用 CLI：`make install-pipid && pipid pair`（详见 [deploy/README.md](deploy/README.md) 与 [pi-extension/README.md](pi-extension/README.md)）。

---

## 在 iPhone 上使用 Pipi

配对后，点首页右下角的 **＋**，选择主机和项目目录，或选择「随手聊」。点项目名称可以折叠或展开任务列表。

- **发送消息**。任务空闲时点箭头发送。任务运行时，轻点箭头排队追问，长按至出现「松开插话」后松手即可插话。滑出按钮再松手会保留草稿。
- **停止任务**。点方块后选择「停止任务」。如果已经输入文字，方块在发送箭头左侧。取消确认会继续执行，草稿不变。
- **查看详情**。长按自己的消息查看时间和发送方式。遇到连接问题时，在「主机管理」中点设备旁的信息按钮查看诊断详情。

## 核心定位

- **用户端零配置（Zero-Config）**：宿主机安装 `pipid` 后运行 `pipid pair`，iPhone 扫码即连；**无需装 Tailscale、无 iOS VPN 槽位冲突**（与 Loon / Surge / Shadowrocket / Clash 完全共存）、无需自备域名或配置 Apple `.p8` 推送密钥。
- **零知识端到端加密中继（`pipi-relay`）**：由开发者托管（亦支持单文件 Go 自托管）的极简盲中继服务。配对时通过 **X25519 + HKDF-SHA256** 协商密钥，所有对话、代码、工具输出与 Plannotator 计划均经 **AES-256-GCM 端到端加密（E2EE）**，并采用持久化递增 `epoch` + 连接内递增 `counter` 彻底杜绝重启后 Nonce 重用。
- **集中 APNs 代推与安全直达**：`.p8` 推送密钥集中托管在 `pipi-relay`，仅接收极简脱敏事件元数据并直推 Apple APNs；点击锁屏通知经 Face ID 秒进原生 Plan 审阅页查看并决策（不做高危的锁屏免解锁盲审放行）。
- **跨平台单文件宿主机守护进程（`pipid`）**：基于 Go 1.27+ 编写，抽象 `agent.Provider` 接口（实现 Pi RPC + 终端 Bridge，预留未来 ACP 多 Agent 扩展），内置纯 Go SQLite 持久化、按需防休眠与 `launchd`/`systemd` 常驻保活模板。
- **纯原生 SwiftUI 计划审阅与独立跨 Agent 审批（核心护城河）**：`pipid` 侧以轻量本地适配器对接 Plannotator JSON API（`GET /api/plan`、`POST /api/approve`、`POST /api/deny` / `POST /api/feedback`），不仅覆盖 `pipid` 托管会话，也支持终端原生 `pi`、Claude Code、OpenCode 等独立触发的本机 Plannotator 审批；iOS 端原生分块渲染 Markdown、支持段落/全文 Comment 批注与 `:::question` 选项卡片，毫秒级秒开。

---

## 系统概览

```mermaid
flowchart LR
    iPhone["Pipi iOS App<br/>(SwiftUI 原生对话 & 原生 Plan 审阅)"]
    APNs["Apple APNs"]
    Relay["pipi-relay (Go 单文件零知识中继)<br/>E2EE 密文路由 / 集中 .p8 APNs 代推"]
    Daemon["pipid (Go 跨平台 Daemon)<br/>E2EE 引擎 / Provider / SQLite / Plannotator 适配器"]
    PiRPC["pi --mode rpc<br/>(托管新建 / Plan-Only)"]
    PiTerm["终端 pi + TS Extension<br/>(工位已有会话无缝接管)"]
    Plan["Plannotator 本地服务<br/>(127.0.0.1 · 含独立跨 Agent 审批)"]

    iPhone <-->|"WSS 443 (X25519 + AES-256-GCM E2EE)"| Relay
    Relay <-->|"出站 WSS 443 (E2EE 密文)"| Daemon
    Daemon <-->|"stdin/stdout JSONL"| PiRPC
    Daemon <-->|"Loopback Bridge (幂等重连)"| PiTerm
    Daemon <-->|"sessions 监听 + 本地 JSON API"| Plan
    Daemon -->|"脱敏事件触发"| Relay
    Relay -->|"ES256 .p8 直推"| APNs
    APNs -->|"锁屏提醒 + pipi:// DeepLink"| iPhone
```

---

## 仓库规划结构

> 当前处于 **M1 极速垂直闭环实施阶段**（已完成 `M0` 全量与 `M1-01`~`M1-07` Go 服务端底座及公网 VPS 部署，并已冻结 [docs/ios-design.md](docs/ios-design.md) iOS 26+ 设计与工程规范，下一步推进 `M1-08`）。

```text
/Users/wyq/Work/Project/2026/Pipi/
├── README.md                    # 项目总览与文档导航（本文件）
├── AGENTS.md                    # 跨 Agent / 跨模型统一工程契约与红线（AI 启动必读）
├── CLAUDE.md                    # Claude Code 兼容入口（@AGENTS.md）
├── Makefile                     # 统一验证与构建入口（make verify / setup-hooks）
├── .editorconfig                # 跨语言代码风格统一
├── .golangci.yml                # Go 静态检查与安全规则配置
├── .swiftlint.yml               # Swift 6 静态检查配置
├── .githooks/pre-commit         # 可选本地提交前门禁（防密钥泄露与契约损坏）
├── .github/workflows/ci.yml     # GitHub Actions 自动化 CI（Go 1.27 / TS / iOS）
├── scripts/
│   ├── verify.sh                # 全仓库自动化门禁脚本
│   └── check-secrets.sh         # 密钥与私钥防泄露扫描脚本
├── docs/
│   ├── prd.md                   # 产品需求文档（精简聚焦 M1/M2 边界、用户故事、iOS 页面规范）
│   ├── architecture.md          # 详细架构设计（ADR 01–09、E2EE 防重放、独立+关联原生审阅、安全边界）
│   ├── ios-design.md            # iOS 26+ 设计风格、Liquid Glass、Local SPM + project.xcproj 架构与 Swift 6 代码规范
│   ├── roadmap.md               # M0 ~ M2 垂直切片 + Dogfooding 实施路线与验收清单
│   ├── TASKS.md                 # 17 个原子化任务拆解（M0-01 ~ M2-04，单会话可独立交付）
│   ├── PROGRESS.md              # 实时进度看板与跨会话交接日志（Session Handoff）
│   ├── spike-findings.md        # M0-03 Pi RPC 与 Plannotator 0.29.24 实测探针报告
│   ├── setup-relay.md           # pipi-relay 单文件 Go 中继 VPS 部署与自托管指南
│   ├── setup-apns.md            # Apple APNs (.p8) 集中配置指南（Bundle ID: com.wyq.pipi）
│   └── setup-tailscale.md       # [参考归档] Tailscale 私有组网说明（含 iOS 单 VPN 冲突说明）
├── protocol/
│   ├── PROTOCOL.md              # 跨端通信协议规范 v1（E2EE 信封、持久化 epoch、原生审批指令、DeepLink）
│   ├── schemas/                 # 机器可验证 JSON Schema（envelope.schema.json）
│   └── test-vectors/            # 跨语言黄金测试向量（e2ee_v1 / jsonl_framing / protocol_frames）
├── relay/                       # [M1-03 已完成] Go 零知识 E2EE 中继与集中 APNs 网关 (pipi-relay)
├── daemon/                      # [M1-07 已完成] Go 跨平台宿主机守护进程 (pipid)
├── pi-extension/                # [M2-02 待实施] 轻量 TypeScript Pi Extension（终端会话同步）
└── ios-app/                     # [M1-08 待实施] 原生 iOS App（iOS 26+ / Swift 6 + SwiftUI, com.wyq.pipi）
```

---

## 文档导航

| 文档 | 内容说明 | 阅读对象 |
| :--- | :--- | :--- |
| [AGENTS.md](AGENTS.md) | 跨 Agent / 跨模型统一协作契约、8 条架构不变量与验收命令 | 所有 AI Agent / 贡献者 |
| [docs/TASKS.md](docs/TASKS.md) | 里程碑、iOS 界面改造任务及验收标准 | 任务认领与开发执行 |
| [docs/PROGRESS.md](docs/PROGRESS.md) | 实时进度状态矩阵与跨会话交接日志（Session Handoff） | 跨 Agent / 跨模型续做 |
| [docs/prd.md](docs/prd.md) | 产品目标、精简聚焦版 M1/M2 边界、独立跨 Agent 审批、iOS 页面与原生审阅规范 | 产品设计 / iOS 开发 |
| [docs/architecture.md](docs/architecture.md) | 架构决策（ADR 01–09）、E2EE 持久化 `epoch`、Plannotator 原生适配器、Provider 与安全模型 | 全栈架构 / Go / iOS |
| [docs/ios-design.md](docs/ios-design.md) | iOS 26+ 视觉设计体系（Liquid Glass）、Local SPM + Xcode 27 `project.xcproj` 架构、Swift 6/SwiftUI 规范与测试门禁 | iOS 设计与研发必读 |
| [protocol/PROTOCOL.md](protocol/PROTOCOL.md) | E2EE 帧格式、配对握手、中继路由、指令/事件集、原生 `review.*` 契约、APNs 契约 | Go / TS / Swift 联调基准 |
| [protocol/test-vectors/README.md](protocol/test-vectors/README.md) | Go / Swift / TS 跨语言黄金加密与协议测试向量说明 | 密码学与联调测试 |
| [docs/roadmap.md](docs/roadmap.md) | M0 探针 → M1 真机可用闭环（Dogfooding）→ M2 精简高价值增强路线 | 项目推进与排期 |
| [docs/setup-relay.md](docs/setup-relay.md) | 开发者/自托管部署 `pipi-relay`（单文件 Go + TLS + 集中 APNs）的实操手册 | 服务端运维必读 |
| [docs/setup-apns.md](docs/setup-apns.md) | 为 `com.wyq.pipi` 申请 `.p8` Auth Key 并接入 `pipi-relay` 与 Xcode 推送的手册 | M1 推送配置必读 |
| [docs/setup-tailscale.md](docs/setup-tailscale.md) | 可选直连方案：使用 Tailscale 私有组网绕过中继的参考配置与 iOS VPN 冲突说明 | 可选直连用户参考 |

---

## 宿主机基准环境（已核对）

| 组件 | 当前环境 | 用途 |
| :--- | :--- | :--- |
| Pi CLI | `/Users/wyq/.local/bin/pi` | 核心 Agent 执行引擎（`--mode rpc` / 终端交互） |
| Plannotator | `/Users/wyq/.local/bin/plannotator` (`0.29.24`) | 本地计划/代码批注与审批服务 |
| Go | **Go 1.27.5**（`/opt/homebrew/bin/go` 已就绪；注意终端 PATH 需优先于 `~/.gvm/gos/go1.25.0/bin`） | 构建跨平台 `pipid` 与 `pipi-relay` |
| Node.js | `v26.13.0` | 构建 `pi-extension` |
| Xcode | `27.3 (Build 27C47)` | 构建原生 iOS 26+ App（`project.xcproj` JSON 格式，Bundle ID: `com.wyq.pipi`） |
| Relay VPS | 已具备公网 VPS 与域名（支持 443 TLS） | M1 阶段直接部署单文件 Go `pipi-relay` |
