# Pipi

> 基于 **Pi Coding Agent** 与 **Plannotator** 的跨平台远程控制系统，**用户端零网络与推送配置**，让你随时随地用 **iPhone 原生 App** 驱动远程电脑（macOS / Linux）工作，并在手机上顺畅发指令、看进度、审批计划、写轻量批注与审阅代码 Diff。

---

## 核心定位

- **用户端零配置（Zero-Config）**：宿主机安装 `pipid` 后运行 `pipid pair`，iPhone 扫码即连；**无需装 Tailscale、无 iOS VPN 槽位冲突**（与 Loon / Surge / Shadowrocket / Clash 完全共存）、无需自备域名或配置 Apple `.p8` 推送密钥。
- **零知识端到端加密中继（`pipi-relay`）**：由开发者托管（亦支持单文件 Go 自托管）的极简盲中继服务。配对时通过 **X25519 + HKDF-SHA256** 协商密钥，所有对话、代码、工具输出与 Plannotator 计划均经 **AES-256-GCM 端到端加密（E2EE）**，中继服务器全程无法窥探任何明文；同时保留**局域网 mDNS / Tailscale 可选直连快路径**。
- **集中 APNs 代推与锁屏极速审批**：`.p8` 推送密钥集中托管在 `pipi-relay`，仅接收极简脱敏事件元数据并直推 Apple APNs；支持 **iOS 锁屏快捷 Approve 按钮**（后台经 E2EE 通道一键放行，不泄密）。
- **跨平台单文件宿主机守护进程（`pipid`）**：基于 Go 编写，抽象 `agent.Provider` 接口（V1 实现 Pi RPC + 终端 Bridge，预留未来 ACP 多 Agent 扩展），内置纯 Go SQLite 持久化、Pi 历史 JSONL 会话续跑、按需防休眠与可选 Git Worktree 并发隔离。
- **E2EE 隧道化的 Plannotator 移动体验**：iOS 端通过原生 `WKURLSchemeHandler`（`pipi-review://{reviewId}/`）将 Plannotator HTTP/SSE 请求经 E2EE 通道直连宿主机本地服务，彻底规避 SPA 子路径反代坑并实现 Plan/Diff 审查全程加密。

---

## 系统概览

```mermaid
flowchart LR
    iPhone["Pipi iOS App<br/>(SwiftUI + WKURLSchemeHandler)"]
    APNs["Apple APNs"]
    Relay["pipi-relay (Go 单文件零知识中继)<br/>E2EE 密文路由 / 集中 .p8 APNs 代推"]
    Daemon["pipid (Go 跨平台 Daemon)<br/>E2EE 引擎 / Provider / SQLite / Plannotator 隧道"]
    PiRPC["pi --mode rpc<br/>(托管新建 / 历史续跑 / Worktree)"]
    PiTerm["终端 pi + TS Extension<br/>(工位已有会话无缝接管)"]
    Plan["Plannotator 本地服务<br/>(127.0.0.1:随机端口)"]

    iPhone <-->|"WSS 443 (X25519 + AES-256-GCM E2EE)"| Relay
    Relay <-->|"出站 WSS 443 (E2EE 密文)"| Daemon
    iPhone -.->|"可选直连快路径 (LAN mDNS / Tailscale)"| Daemon
    Daemon <-->|"stdin/stdout JSONL"| PiRPC
    Daemon <-->|"Loopback Bridge (幂等重连)"| PiTerm
    Daemon <-->|"sessions 监听 + 本地 HTTP/SSE 转发"| Plan
    Daemon -->|"脱敏事件触发"| Relay
    Relay -->|"ES256 .p8 直推"| APNs
    APNs -->|"锁屏唤醒 / 快捷 Approve / pipi://"| iPhone
```

---

## 仓库规划结构

> 当前处于 **Phase 0 文档冻结阶段**，已完成零配置 E2EE 架构、PRD、通信协议、路线图与部署手册沉淀，评审确认后按阶段落地业务代码。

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
│   ├── prd.md                   # 产品需求文档（MVP 范围、用户故事、iOS 核心页面与交互规范）
│   ├── architecture.md          # 详细架构设计（ADR、E2EE 中继、WKURLSchemeHandler、Provider、安全边界）
│   ├── roadmap.md               # Phase 0 ~ Phase 5 分阶段实施计划与验收清单
│   ├── TASKS.md                 # 24 个原子化任务拆解（P1-01 ~ P5-04，单会话可独立交付）
│   ├── PROGRESS.md              # 实时进度看板与跨会话交接日志（Session Handoff）
│   ├── setup-relay.md           # pipi-relay 单文件 Go 中继 VPS 部署与自托管指南
│   ├── setup-apns.md            # Apple APNs (.p8) 集中配置指南（Bundle ID: com.wyq.pipi）
│   └── setup-tailscale.md       # [可选] Tailscale 私有直连备选指南（含 iOS 单 VPN 冲突说明）
├── protocol/
│   ├── PROTOCOL.md              # 跨端通信协议规范 v1（E2EE 信封、中继路由、指令/事件集、隧道、DeepLink）
│   ├── schemas/                 # 机器可验证 JSON Schema（envelope.schema.json）
│   └── test-vectors/            # 跨语言黄金测试向量（e2ee_v1 / jsonl_framing / protocol_frames）
├── relay/                       # [待实施] Go 零知识 E2EE 中继与集中 APNs 网关 (pipi-relay)
├── daemon/                      # [待实施] Go 跨平台宿主机守护进程 (pipid)
├── pi-extension/                # [待实施] 轻量 TypeScript Pi Extension（终端会话同步）
└── ios-app/                     # [待实施] 原生 iOS App（Swift 6 + SwiftUI, com.wyq.pipi）
```

---

## 文档导航

| 文档 | 内容说明 | 阅读对象 |
| :--- | :--- | :--- |
| [AGENTS.md](AGENTS.md) | 跨 Agent / 跨模型统一协作契约、8 条架构不变量与验收命令 | 所有 AI Agent / 贡献者 |
| [docs/TASKS.md](docs/TASKS.md) | Phase 1 ~ 5 的 24 个原子化任务拆解与精确 DoD | 任务认领与开发执行 |
| [docs/PROGRESS.md](docs/PROGRESS.md) | 实时进度状态矩阵与跨会话交接日志（Session Handoff） | 跨 Agent / 跨模型续做 |
| [docs/prd.md](docs/prd.md) | 产品目标、零配置体验、MVP/V1.1 边界、核心流程与 iOS 页面规范 | 产品设计 / iOS 开发 |
| [docs/architecture.md](docs/architecture.md) | 架构决策（ADR 01–09）、E2EE 中继、Plannotator 隧道、Provider 抽象、持久化与安全模型 | 全栈架构 / Go / iOS |
| [protocol/PROTOCOL.md](protocol/PROTOCOL.md) | E2EE 帧格式、配对握手、中继路由、指令/事件集、UI 双向交互、HTTP/SSE 隧道、APNs 契约 | Go / TS / Swift 联调基准 |
| [protocol/test-vectors/README.md](protocol/test-vectors/README.md) | Go / Swift / TS 跨语言黄金加密与协议测试向量说明 | 密码学与联调测试 |
| [docs/roadmap.md](docs/roadmap.md) | 分 6 个阶段（Phase 0 ~ 5）的交付物、测试策略与真机验收标准 | 项目推进与排期 |
| [docs/setup-relay.md](docs/setup-relay.md) | 开发者/自托管部署 `pipi-relay`（单文件 Go + TLS + 集中 APNs）的实操手册 | 服务端运维必读 |
| [docs/setup-apns.md](docs/setup-apns.md) | 为 `com.wyq.pipi` 申请 `.p8` Auth Key 并接入 `pipi-relay` 与 Xcode 交互式推送的手册 | Phase 3 推送配置必读 |
| [docs/setup-tailscale.md](docs/setup-tailscale.md) | 可选直连方案：使用 Tailscale 私有组网绕过中继的参考配置与 iOS VPN 冲突说明 | 可选直连用户参考 |

---

## 宿主机基准环境（已核对）

| 组件 | 当前环境 | 用途 |
| :--- | :--- | :--- |
| Pi CLI | `/Users/wyq/.local/bin/pi` | 核心 Agent 执行引擎（`--mode rpc` / 终端交互） |
| Plannotator | `/Users/wyq/.local/bin/plannotator` (`0.29.24`) | 本地计划/代码 Diff 批注与审批服务 |
| Go | 目标 **Go 1.27+**（当前本机 `/opt/homebrew/bin/go` 为 `1.21.0`，建议 `brew upgrade go` 或通过 `GOTOOLCHAIN=auto` 自动拉取） | 构建跨平台 `pipid` 与 `pipi-relay` |
| Node.js | `v26.13.0` | 构建 `pi-extension` |
| Xcode | `27.2 (Build 27B52)` | 构建原生 iOS App（Bundle ID: `com.wyq.pipi`） |
| Relay VPS | 自有公网 VPS（支持 443 TLS） | 部署单文件 Go `pipi-relay`（支持开发者托管与自托管） |
